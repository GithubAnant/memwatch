# Memwatch 2

Native macOS memory and storage monitor. Rust collects process footprints, VM statistics and disk usage. AppKit hosts the original dashboard in a local WebKit view. SQLite is compiled into the app. No server or Python runtime is needed.

## Build

Use Xcode with its command line tools and a current stable Rust toolchain on macOS 13 or newer.

    ./build.sh
    open build/native/Memwatch.app

The build signs the app locally and leaves any installed copy alone. Quit the old copy before switching versions. Open Settings with ⌘, to change the refresh interval or login behavior. Right-click the Memwatch icon and toggle Menu Bar Mode to switch between the compact popover and the full window.

## Memory

Click an app to inspect its processes. The × opens a confirmation with Quit and Force Quit. Force Quit can discard unsaved work. Process IDs and start times are checked again before sending a signal. Apps are grouped by bundle path. Separate command-line processes stay separate.

RAM is physical footprint where available. An approximation sign means resident size. A dash means the reading is unavailable. While Memory is visible, a background /usr/bin/top sample fills restricted readings every 15 seconds. The fast native path takes priority. Cached values expire after 30 seconds and require a matching process ID and executable path or name. They never enable Quit. New processes can show a dash until the next sample. The colored bar breaks down system memory. The small bars compare each row with the largest group.

## History and alerts

View → Memory History shows the last hour of app trends. Samples include timestamps, system memory and app bundle paths with usage. They stay in ~/Library/Application Support/Memwatch/history.sqlite and are pruned after 24 hours when recording new samples. Folder scans stay in memory.

A growth warning needs at least 256 MiB of growth over roughly ten minutes and eight rising readings. Growth can be normal. It cannot prove a leak. After 30 seconds of macOS pressure warnings or less than 15% available, Memwatch flags a fast-growing or large app for inspection. Hover over the menu bar icon to read the warning.

## Disk

Choose a folder and inspect its largest children or the 100 largest files of at least 10 MiB in its tree. Sizes count allocated blocks, skip symbolic link targets and count hard links once. Protected folders can make totals partial. Use View → Large Files to list the largest files. Click Show to reveal an item in Finder. Click Rescan to refresh the current folder.

## Checks

    MACOSX_DEPLOYMENT_TARGET=13.0 cargo test --release --locked
    build/native/Memwatch.app/Contents/MacOS/Memwatch --benchmark

Add --coverage after --benchmark to measure the initial top pass and five subsequent refreshes with its cache. The benchmark takes five samples using a temporary history database. It includes the Swift decoder and excludes view rendering. The previous browser-only version remains available separately in memwatch.py.

MIT
