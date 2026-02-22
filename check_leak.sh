#!/bin/bash
# check_leak.sh — Monitor RootDomainUserClient count and test camera
#
# Run this in a second terminal while repro_iokit_leak runs in the first.

set -euo pipefail

echo "IOKit Leak Monitor"
echo "=================="
echo ""

# Show current count
count=$(ioclasscount RootDomainUserClient 2>/dev/null | awk -F= '{print $2}' | tr -d ' ')
echo "Current RootDomainUserClient count: $count"
echo ""

# Show top creators
echo "Top creators:"
ioreg -l -n IOPMrootDomain 2>/dev/null | grep IOUserClientCreator | sort | uniq -c | sort -rn | head -5
echo ""

# Test camera
echo "Testing camera discovery (10s timeout)..."
result=$(perl -e 'alarm 10; exec @ARGV' swift -e '
import AVFoundation
let t0 = CFAbsoluteTimeGetCurrent()
let cameras = AVCaptureDevice.DiscoverySession(
    deviceTypes: [.builtInWideAngleCamera, .external],
    mediaType: .video,
    position: .unspecified).devices
let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
print(String(format: "cameras=%d discovery=%.0fms", cameras.count, ms))
' 2>/dev/null || echo "TIMEOUT — camera discovery hung (>10s)")

echo "Result: $result"
echo ""

if echo "$result" | grep -q "TIMEOUT"; then
    echo "*** CAMERA IS BROKEN — IOKit pool likely exhausted ***"
else
    echo "Camera is working."
fi
