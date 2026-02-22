# IOKit RootDomainUserClient Exhaustion Breaks Camera/Mic System-Wide

## Summary

A single unprivileged userspace process can exhaust the `IOPMrootDomain` UserClient pool by leaking `IORegisterForSystemPower()` connections. Once exhausted, CoreMediaIO initialization hangs indefinitely in `IOServiceOpen()`, making **all cameras and microphones unavailable to every app on the system**. Recovery requires killing the leaking process or rebooting.

## Impact

- **All cameras become invisible** — `AVCaptureDevice.DiscoverySession` returns 0 devices after a 15+ second hang
- **All apps affected** — FaceTime, Zoom, Chrome, any app using AVFoundation camera APIs
- **Microphone discovery also blocked** — CMIO initialization gate affects audio devices too
- **No user-visible indication** of what's wrong — apps just report "no camera found"
- **Only recovery is killing the leaking process or rebooting**

I experienced this bug in production for **multiple years** across **multiple MacBook hardware generations** (Intel and Apple Silicon) and **multiple macOS versions**. The cause migrated with my backup restore because the leaking app was restored each time. The only workaround I knew was force rebooting.

## Quick Reproduction

```bash
# Build
clang -o repro_iokit_leak repro_iokit_leak.c -framework IOKit -framework CoreFoundation

# Terminal 1: Leak 900 connections
./repro_iokit_leak 900

# Terminal 2: Verify leak
ioclasscount RootDomainUserClient    # Should show baseline + 900

# Terminal 2: Test camera — THIS WILL HANG
swift -e 'import AVFoundation; print(AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices.count)'

# Terminal 1: Press Enter to release connections
# Terminal 2: Camera immediately recovers
```

## Confirmed Reproduction

Tested 2026-02-21 on macOS 14.8.1 (23J30), Apple M2 MacBook Air:

1. Baseline: `ioclasscount RootDomainUserClient` = 126, camera works (3 cameras, 534ms)
2. Run `./repro_iokit_leak 900` — leaks 900 connections
3. `ioclasscount RootDomainUserClient` = 1026
4. Camera discovery **hangs indefinitely** (>10s timeout, 0 cameras)
5. Press Enter to exit repro (releases connections)
6. Camera discovery **immediately recovers** (3 cameras)

Fully deterministic and repeatable.

## Root Cause

`IORegisterForSystemPower()` creates a `RootDomainUserClient` kernel object. If the caller does not call `IODeregisterForSystemPower()`, the connection persists until the process exits. There is **no per-process limit** on the number of `RootDomainUserClient` instances.

CoreMediaIO's `CMIO::DAL::System::InitializeShell()` calls `CMIO::DAL::DALPowerManagement::Initialize()`, which calls `IORegisterForSystemPower()` → `IOServiceOpen()`. When the `RootDomainUserClient` pool is exhausted, `IOServiceOpen()` blocks in `mach_msg2_trap` waiting for a kernel reply that never comes. This blocks the `dispatch_once` that initializes the CMIO DAL singleton, which blocks all camera device enumeration.

## Call Stack (from `sample` of hung process)

```
AVCaptureDevice.DiscoverySession(...)
  +[AVCaptureDALDevice devices]
    +[AVCaptureDALDevice _ensureDeviceList]  (dispatch_once)
      +[AVCaptureDALDevice _refreshDevices]
        CMIOObjectGetPropertyDataSize
          CMIO::DAL::System::CheckOutInstance()
            CMIO::DAL::System::InitializeShell()
              CMIO::DAL::DALPowerManagement::Initialize()
                IORegisterForSystemPower
                  IOServiceOpen
                    io_service_open_extended
                      mach_msg2_trap  ← BLOCKED FOREVER
```

## Real-World Trigger

In my case, the leak came from **Billings Pro** (time-tracking app). Its sync process (`Billings Pro Syn`) leaked 887 `RootDomainUserClient` connections over ~9 days of uptime:

```
$ ioreg -l -n IOPMrootDomain | grep IOUserClientCreator | sort | uniq -c | sort -rn | head 5
    887     "IOUserClientCreator" = "pid 78776, Billings Pro Syn"
    118     "IOUserClientCreator" = "pid 402, WindowServer"
     11     "IOUserClientCreator" = "pid 402, WindowServer"
      9     "IOUserClientCreator" = "pid 42737, PerfPowerService"
```

## Diagnostic Commands

```bash
# Check current RootDomainUserClient count (normal: ~100-130)
ioclasscount RootDomainUserClient

# Find which process is leaking
ioreg -l -n IOPMrootDomain | grep IOUserClientCreator | sort | uniq -c | sort -rn | head 5
```

## Suggested Fixes

### 1. Per-process IOKit UserClient limits (kernel)
Enforce a maximum number of `RootDomainUserClient` instances per process (e.g., 50). Return an error rather than accepting unbounded connections.

### 2. Timeout in CoreMediaIO initialization (framework)
`CMIO::DAL::DALPowerManagement::Initialize()` should use a timeout on `IOServiceOpen()` rather than blocking indefinitely. If power management registration fails, CMIO should still function — camera discovery doesn't need power callbacks to enumerate devices.

### 3. Resource accounting and warnings (system)
When a process accumulates an abnormal number of UserClient instances, log a warning and/or surface it in Activity Monitor. Currently there is zero visibility into this failure mode.

## Environment

- macOS 14.8.1 (23J30)
- Apple M2 (MacBook Air, J413AP)
- Reproduced on: macOS 13.x and 14.x, Intel (x86_64) and Apple Silicon (arm64)

## Files

- `repro_iokit_leak.c` — Minimal reproduction program
- `check_leak.sh` — Monitoring/verification script
