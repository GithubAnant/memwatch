mod fallback;
use libc::*;
use rusqlite::{params, Connection};
use serde::Serialize;
use std::{
    collections::{HashMap, HashSet},
    ffi::{CStr, CString},
    mem::{size_of, zeroed},
    os::unix::fs::MetadataExt,
    path::Path,
    sync::{
        atomic::{AtomicU64, Ordering},
        OnceLock,
    },
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Serialize)]
struct Process {
    pid: i32,
    start: u64,
    estimated: bool,
    fallback: bool,
    missing: bool,
    cmprs: Option<u64>,
    name: String,
    bytes: u64,
}
#[derive(Serialize)]
struct Group {
    id: String,
    name: String,
    bytes: u64,
    procs: Vec<Process>,
    growth: Option<i64>,
    rising: bool,
    trend: Vec<(i64, u64)>,
}
#[derive(Serialize)]
struct Snapshot {
    total: u64,
    used: u64,
    wired: u64,
    compressed: u64,
    cached: u64,
    swap: u64,
    swap_total: u64,
    available: Option<i32>,
    apps: Vec<Group>,
    history: Vec<(i64, u64)>,
    history_error: bool,
    skipped: usize,
}

fn usage(pid: i32) -> Option<rusage_info_v2> {
    unsafe {
        let mut u: rusage_info_v2 = zeroed();
        (proc_pid_rusage(pid, RUSAGE_INFO_V2, (&mut u as *mut rusage_info_v2).cast()) == 0)
            .then_some(u)
    }
}
fn identity(path: &str, pid: i32) -> (String, String) {
    if let Some((base, _)) = path.split_once(".app/") {
        return (
            format!("{base}.app"),
            base.rsplit('/').next().unwrap_or(base).into(),
        );
    }
    // Cursor ships its own Node executable. Keep each CLI process separately actionable.
    if path.contains("/cursor-agent/versions/") && path.ends_with("/node") {
        return (format!("pid:{pid}"), "Cursor Agent".into());
    }
    let name = path.rsplit('/').next().unwrap_or(path);
    (
        format!("pid:{pid}"),
        if name.is_empty() {
            format!("Process {pid}")
        } else {
            name.into()
        },
    )
}
fn pids() -> Vec<i32> {
    let mut pids =
        vec![0i32; unsafe { proc_listallpids(std::ptr::null_mut(), 0) }.max(0) as usize + 256];
    let count = unsafe { proc_listallpids(pids.as_mut_ptr().cast(), (pids.len() * 4) as i32) };
    pids.truncate(count.max(0) as usize);
    pids
}
fn process_path(pid: i32) -> String {
    let mut buf = [0u8; 4096];
    let n = unsafe { proc_pidpath(pid, buf.as_mut_ptr().cast(), 4096) };
    let n = if n > 0 {
        n
    } else {
        unsafe { proc_name(pid, buf.as_mut_ptr().cast(), 4096) }
    };
    let path = String::from_utf8_lossy(&buf[..n.max(0) as usize]);
    path.into_owned()
}
fn processes() -> (Vec<Group>, usize) {
    let mut groups = HashMap::new();
    let mut skipped = 0;
    for pid in pids() {
        let path = process_path(pid);
        let mut fallback = false;
        let mut missing = false;
        let u = usage(pid);
        let (bytes, start) = if let Some(u) = &u {
            (u.ri_phys_footprint, u.ri_proc_start_abstime)
        } else if let Some(value) = fallback::lookup(pid, &path) {
            fallback = true;
            (value, 0)
        } else {
            let mut task: proc_taskinfo = unsafe { zeroed() };
            let len = size_of::<proc_taskinfo>() as i32;
            if unsafe {
                proc_pidinfo(
                    pid,
                    PROC_PIDTASKINFO,
                    0,
                    (&mut task as *mut proc_taskinfo).cast(),
                    len,
                )
            } != len
            {
                skipped += 1;
                missing = true;
                task.pti_resident_size = 0;
            }
            (task.pti_resident_size, 0)
        };
        let (id, name) = identity(&path, pid);
        let g = groups.entry(id.clone()).or_insert_with(|| Group {
            id,
            name,
            bytes: 0,
            procs: vec![],
            growth: None,
            rising: false,
            trend: vec![],
        });
        g.bytes += bytes;
        g.procs.push(Process {
            pid,
            start,
            estimated: u.is_none() && !fallback && !missing,
            fallback,
            missing,
            cmprs: fallback::compressed(pid, &path),
            name: path.rsplit('/').next().unwrap_or("").into(),
            bytes,
        });
    }
    let mut apps: Vec<_> = groups.into_values().collect();
    for g in &mut apps {
        g.procs.sort_unstable_by_key(|p| std::cmp::Reverse(p.bytes))
    }
    apps.sort_unstable_by_key(|g| std::cmp::Reverse(g.bytes));
    (apps, skipped)
}
unsafe fn sys<T: Copy>(key: &CStr) -> Option<T> {
    let mut out: T = zeroed();
    let mut len = size_of::<T>();
    (sysctlbyname(
        key.as_ptr(),
        (&mut out as *mut T).cast(),
        &mut len,
        std::ptr::null_mut(),
        0,
    ) == 0
        && len == size_of::<T>())
    .then_some(out)
}
#[allow(deprecated)]
fn snapshot(full: bool) -> Option<Snapshot> {
    static HOST: OnceLock<u32> = OnceLock::new();
    unsafe {
        let mut vm: vm_statistics64 = zeroed();
        let mut count = HOST_VM_INFO64_COUNT;
        if host_statistics64(
            *HOST.get_or_init(|| mach_host_self()),
            HOST_VM_INFO64,
            (&mut vm as *mut vm_statistics64).cast(),
            &mut count,
        ) != 0
        {
            return None;
        }
        let page = sysconf(_SC_PAGESIZE) as u64;
        let wired = vm.wire_count as u64 * page;
        let compressed = vm.compressor_page_count as u64 * page;
        let (apps, skipped) = if full { processes() } else { (vec![], 0) };
        let swap = sys::<xsw_usage>(c"vm.swapusage")?;
        Some(Snapshot {
            total: sys(c"hw.memsize")?,
            used: vm.internal_page_count.saturating_sub(vm.purgeable_count) as u64 * page
                + wired
                + compressed,
            wired,
            compressed,
            cached: (vm.external_page_count as u64 + vm.purgeable_count as u64) * page,
            swap: swap.xsu_used,
            swap_total: swap.xsu_total,
            available: sys(c"kern.memorystatus_level"),
            apps,
            history: vec![],
            history_error: false,
            skipped,
        })
    }
}

fn history(db: &mut Connection, s: &mut Snapshot, now: i64) -> rusqlite::Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS samples(t INTEGER PRIMARY KEY, used INTEGER, apps TEXT)",
    )?;
    let last: i64 = db.query_row("SELECT coalesce(max(t),0) FROM samples", [], |r| r.get(0))?;
    if now - last >= 60 {
        let sizes: HashMap<_, _> = s
            .apps
            .iter()
            .filter(|a| a.id.ends_with(".app") && !a.procs.iter().any(|p| p.missing))
            .map(|a| (&a.id, a.bytes))
            .collect();
        let tx = db.transaction()?;
        tx.execute("DELETE FROM samples WHERE t < ?", [now - 86400])?;
        tx.execute(
            "INSERT OR REPLACE INTO samples VALUES(?,?,?)",
            params![now, s.used as i64, serde_json::to_string(&sizes).unwrap()],
        )?;
        tx.commit()?;
    }
    let mut q = db.prepare("SELECT t,used,apps FROM samples WHERE t>=? ORDER BY t")?;
    let mut series = Vec::new();
    let mut rows = q.query([now - 3600])?;
    while let Some(row) = rows.next()? {
        let t = row.get(0)?;
        s.history.push((t, row.get::<_, i64>(1)? as u64));
        if let Some(json) = row.get::<_, Option<String>>(2)? {
            if let Ok(map) = serde_json::from_str::<HashMap<String, u64>>(&json) {
                series.push((t, map))
            }
        }
    }
    for app in s.apps.iter_mut().filter(|a| a.id.ends_with(".app")) {
        app.trend = series
            .iter()
            .filter_map(|(t, map)| map.get(&app.id).map(|&b| (*t, b)))
            .collect();
    }
    series.retain(|(t, _)| *t >= now - 660);
    if series.len() >= 10 && now - series[0].0 >= 600 {
        for a in &mut s.apps {
            let values: Vec<_> = series
                .iter()
                .filter_map(|(_, m)| m.get(&a.id))
                .copied()
                .collect();
            if values.len() != series.len() {
                continue;
            }
            let diff = a.bytes as i64 - values[0] as i64;
            a.growth = Some(diff);
            a.rising =
                diff >= 256 * 1024 * 1024 && values.windows(2).filter(|v| v[1] > v[0]).count() >= 8;
        }
    }
    Ok(())
}
fn encode(v: impl Serialize) -> *mut c_char {
    serde_json::to_vec(&v)
        .ok()
        .and_then(|b| CString::new(b).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}
#[no_mangle]
pub extern "C" fn mw_sample(full: bool, db: *const c_char) -> *mut c_char {
    let Some(mut s) = snapshot(full) else {
        return std::ptr::null_mut();
    };
    if full && !db.is_null() {
        let path = unsafe { CStr::from_ptr(db) }.to_string_lossy();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs() as i64;
        s.history_error = Connection::open(path.as_ref())
            .and_then(|mut c| history(&mut c, &mut s, now))
            .is_err();
    }
    encode(s)
}
#[no_mangle]
pub extern "C" fn mw_valid(pid: i32, start: u64) -> bool {
    pid > 1
        && pid != unsafe { getpid() }
        && start != 0
        && usage(pid).is_some_and(|u| u.ri_proc_start_abstime == start)
}
#[no_mangle]
pub unsafe extern "C" fn mw_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr))
    }
}

static GENERATION: AtomicU64 = AtomicU64::new(0);
#[no_mangle]
pub extern "C" fn mw_cancel() -> u64 {
    GENERATION.fetch_add(1, Ordering::Relaxed) + 1
}
#[derive(Serialize)]
struct Entry {
    path: String,
    dir: bool,
    bytes: u64,
    partial: bool,
}
type Largest = std::collections::BinaryHeap<std::cmp::Reverse<(u64, String)>>;
fn measure(path: &Path, token: u64, seen: &mut HashSet<(u64, u64)>, large: &mut Largest) -> Entry {
    let mut entry = Entry {
        path: path.to_string_lossy().into_owned(),
        dir: false,
        bytes: 0,
        partial: false,
    };
    let mut stack = vec![path.to_owned()];
    let mut dev = None;
    while let Some(p) = stack.pop() {
        if token != 0 && GENERATION.load(Ordering::Relaxed) != token {
            entry.partial = true;
            break;
        }
        let Ok(meta) = p.symlink_metadata() else {
            entry.partial = true;
            continue;
        };
        if dev.is_none() {
            entry.dir = meta.is_dir();
            dev = Some(meta.dev())
        }
        if Some(meta.dev()) != dev {
            continue;
        }
        if !meta.is_dir() && meta.nlink() > 1 && !seen.insert((meta.dev(), meta.ino())) {
            continue;
        }
        let bytes = meta.blocks() * 512;
        entry.bytes += bytes;
        if token != 0
            && meta.is_file()
            && bytes >= 10 * 1024 * 1024
            && (large.len() < 100 || bytes > large.peek().unwrap().0 .0)
        {
            if let Some(name) = p.to_str() {
                large.push(std::cmp::Reverse((bytes, name.to_owned())));
                if large.len() > 100 {
                    large.pop();
                }
            }
        }
        if meta.is_dir() {
            match p.read_dir() {
                Ok(items) => {
                    for item in items {
                        match item {
                            Ok(i) => stack.push(i.path()),
                            Err(_) => entry.partial = true,
                        }
                    }
                }
                Err(_) => entry.partial = true,
            }
        }
    }
    entry
}
#[no_mangle]
pub unsafe extern "C" fn mw_size(path: *const c_char) -> i64 {
    let e = measure(
        Path::new(CStr::from_ptr(path).to_string_lossy().as_ref()),
        0,
        &mut HashSet::new(),
        &mut Largest::new(),
    );
    if e.partial {
        -1
    } else {
        e.bytes as i64
    }
}
#[no_mangle]
pub unsafe extern "C" fn mw_scan(
    path: *const c_char,
    token: u64,
    send: extern "C" fn(*mut c_char, u64),
) -> bool {
    let Ok(items) = std::fs::read_dir(CStr::from_ptr(path).to_string_lossy().as_ref()) else {
        return false;
    };
    let mut seen = HashSet::new();
    let mut batch = vec![];
    let mut large = Largest::new();
    let mut tick = std::time::Instant::now();
    let mut ok = true;
    for item in items {
        if GENERATION.load(Ordering::Relaxed) != token {
            return false;
        }
        let Ok(i) = item else {
            ok = false;
            continue;
        };
        if i.path().to_str().is_none() {
            ok = false;
            continue;
        }
        batch.push(measure(&i.path(), token, &mut seen, &mut large));
        if tick.elapsed().as_millis() > 150 || batch.len() >= 4096 {
            send(encode(serde_json::json!({"rows":batch,"large":[]})), token);
            batch.clear();
            tick = std::time::Instant::now();
        }
    }
    let files: Vec<_> = large
        .into_sorted_vec()
        .into_iter()
        .map(|std::cmp::Reverse((bytes, path))| Entry {
            bytes,
            path,
            dir: false,
            partial: false,
        })
        .collect();
    send(
        encode(serde_json::json!({"rows":batch,"large":files})),
        token,
    );
    ok
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn disk_scan() {
        let dir = std::env::temp_dir().join(format!("mw-test-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        for i in 0..305 {
            std::fs::write(dir.join(i.to_string()), [1; 4096]).unwrap()
        }
        std::fs::write(dir.join("big"), vec![5u8; 11 << 20]).unwrap();
        std::os::unix::fs::symlink(&dir, dir.join("loop")).unwrap();
        std::fs::hard_link(dir.join("big"), dir.join("copy")).unwrap();
        let mut large = Largest::new();
        let generation = mw_cancel();
        let e = measure(&dir, generation, &mut HashSet::new(), &mut large);
        assert!(!e.partial && e.bytes >= (11 << 20) + 305 * 4096 && e.bytes < (22 << 20));
        assert_eq!(large.len(), 1);
        mw_cancel();
        assert!(measure(&dir, generation, &mut HashSet::new(), &mut large).partial);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn grouping() {
        assert_eq!(
            identity("/home/.local/share/cursor-agent/versions/1/node", 22),
            ("pid:22".into(), "Cursor Agent".into())
        );
        assert_eq!(identity("/opt/homebrew/bin/node", 23).1, "node");
        assert_eq!(
            identity("/A/Foo.app/Contents/Helper.app/bin", 2).0,
            "/A/Foo.app"
        );
        assert_ne!(identity("/A/Foo.app/bin", 2), identity("/B/Foo.app/bin", 3));
        assert_ne!(identity("/bin/node", 3), identity("/bin/node", 4));
    }
    #[test]
    fn growth() {
        let mut db = Connection::open_in_memory().unwrap();
        for i in 0..=10 {
            let mut s = snapshot(false).unwrap();
            s.apps.push(Group {
                id: "Test.app".into(),
                name: "Test".into(),
                bytes: i * 32 * 1024 * 1024,
                procs: vec![],
                growth: None,
                rising: false,
                trend: vec![],
            });
            history(&mut db, &mut s, 1000 + i as i64 * 60).unwrap();
            assert_eq!(s.apps[0].rising, i == 10);
        }
    }
    #[test]
    fn sample() {
        for _ in 0..5 {
            let t = std::time::Instant::now();
            let s = snapshot(true).unwrap();
            let bytes = serde_json::to_vec(&s).unwrap();
            println!(
                "{:?} {} groups {} procs {} skipped {} bytes {} used",
                t.elapsed(),
                s.apps.len(),
                s.apps.iter().map(|g| g.procs.len()).sum::<usize>(),
                s.skipped,
                bytes.len(),
                s.used
            );
            assert!(s.used > 0 && s.apps.len() > 1);
        }
    }
}
