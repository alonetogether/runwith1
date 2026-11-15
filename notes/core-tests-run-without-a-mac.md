**`RunWithCore` builds and tests on Linux with the open-source Swift toolchain, which is why the effort model has no platform imports — the constraint is load-bearing, not tidiness.**

The payoff is concrete: the whole suite replays a four-minute recorded run 50
times and finishes in well under a second. Threshold tuning is an inner loop
instead of a trip outside.

### Getting a toolchain in a fresh cloud session

No Swift is installed by default and `download.swift.org` is blocked by the
default network policy. The "Run With" cloud environment now allows that one
host. In a fresh container:

```bash
curl -sSL -o /tmp/swift.tar.gz \
  https://download.swift.org/swift-6.2-release/ubuntu2404/swift-6.2-RELEASE/swift-6.2-RELEASE-ubuntu24.04.tar.gz
mkdir -p /opt/swift && tar -xzf /tmp/swift.tar.gz -C /opt/swift --strip-components=1
ln -sf /opt/swift/usr/bin/swift /usr/local/bin/swift
apt-get install -y libcurl4t64 libpython3.12   # the only deps not already present
```

About a gigabyte and a few minutes. Everything else Swift needs is already in the
Ubuntu 24.04 image.

Then:

```bash
cd RunWithCore && swift test
```

### What this does and does not prove

It proves the domain core is correct and genuinely platform-free. It proves
nothing about `CMPedometer`, `CLLocation`, SwiftUI, `HKWorkoutBuilder`, signing,
or anything that needs Xcode — none of which exist on Linux. Anything written
against those frameworks from a cloud session is **unverified code**, however
confident it looks, and the brief's warning about stale Apple API recall applies
with full force.

Keep the line where it is. If a platform import ever has to appear in
`Sources/RunWithCore`, the architecture has drifted and the Android client got
more expensive.

### swift-testing filter syntax

`swift test --filter` matches the **function** name, not the display name in
`@Test("...")`. `--filter fixtureReplaysToExpectedArc` works; the quoted
description silently matches nothing and reports "0 tests passed", which looks
like success.
