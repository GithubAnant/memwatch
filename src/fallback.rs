// macOS top has access to footprints libproc can withhold from our process.
// This cache supplies display data only. It never grants permission to quit.
use std::{
    collections::HashMap,
    process::Command,
    sync::Mutex,
    time::{Duration, Instant},
};

struct Readings {
    taken: Instant,
    by_pid: HashMap<i32, (String, u64, Option<u64>)>,
}
static CACHE: Mutex<Option<Readings>> = Mutex::new(None);

fn parse_line(line: &str) -> Option<(i32, u64)> {
    let mut fields = line.split_ascii_whitespace();
    let pid = fields.next()?.parse::<i32>().ok()?;
    let size = fields.next()?;
    Some((pid, parse_size(size)?))
}
fn parse_size(size: &str) -> Option<u64> {
    let size = size.trim_end_matches(['+', '-']);
    let shift = match size.as_bytes().last()? {
        b'B' => 0,
        b'K' => 10,
        b'M' => 20,
        b'G' => 30,
        b'T' => 40,
        _ => return None,
    };
    let n = size[..size.len() - 1].parse::<f64>().ok()?;
    (n.is_finite() && n >= 0.0).then_some((n * (1u64 << shift) as f64) as u64)
}
impl Readings {
    fn get(&self, pid: i32, name: &str) -> Option<u64> {
        if self.taken.elapsed() > Duration::from_secs(30) {
            return None;
        }
        let (original, bytes, _) = self.by_pid.get(&pid)?;
        (name == original).then_some(*bytes)
    }
}
pub(super) fn lookup(pid: i32, name: &str) -> Option<u64> {
    CACHE.lock().ok()?.as_ref()?.get(pid, name)
}
pub(super) fn compressed(pid: i32, name: &str) -> Option<u64> {
    let cache = CACHE.lock().ok()?;
    let r = cache.as_ref()?;
    r.get(pid, name)?;
    r.by_pid.get(&pid)?.2
}
#[no_mangle]
pub extern "C" fn mw_refresh_restricted() -> bool {
    let taken = Instant::now();
    let names: HashMap<_, _> = super::pids()
        .into_iter()
        .map(|pid| (pid, super::process_path(pid)))
        .collect();
    let Ok(out) = Command::new("/usr/bin/top")
        .env("LC_ALL", "C")
        .args(["-l", "1", "-stats", "pid,mem,cmprs"])
        .output()
    else {
        return false;
    };
    if !out.status.success() {
        return false;
    }
    let by_pid: HashMap<_, _> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let (pid, bytes) = parse_line(line)?;
            Some((
                pid,
                (
                    names.get(&pid)?.clone(),
                    bytes,
                    line.split_ascii_whitespace().nth(2).and_then(parse_size),
                ),
            ))
        })
        .collect();
    if by_pid.is_empty() {
        return false;
    }
    let Ok(mut cache) = CACHE.lock() else {
        return false;
    };
    *cache = Some(Readings { taken, by_pid });
    true
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn top_formats() {
        assert_eq!(parse_line("0 64M"), Some((0, 64 << 20)));
        assert_eq!(parse_line(" 13 1.5G- "), Some((13, 3 << 29)));
        assert_eq!(parse_line("32 100K+"), Some((32, 100 << 10)));
        assert_eq!(parse_line("42 0B"), Some((42, 0)));
        for bad in ["PID MEM", "123 --", "13 NaNG", "12 -1K", "11 25X"] {
            assert_eq!(parse_line(bad), None)
        }
    }
    #[test]
    fn expires_and_rejects_changed_processes() {
        let mut cache = Readings {
            taken: Instant::now(),
            by_pid: HashMap::from([(4, ("a".into(), 10, None))]),
        };
        assert_eq!(cache.get(4, "a"), Some(10));
        assert_eq!(cache.get(4, "b"), None);
        cache.taken -= Duration::from_secs(31);
        assert_eq!(cache.get(4, "a"), None)
    }
}
