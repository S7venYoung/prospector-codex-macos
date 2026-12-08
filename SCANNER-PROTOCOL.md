# Scanner unknown metrics fix

Update the macOS app and the **ZMK Prospector scanner** firmware together.
This is not an ESP32 Cube firmware update.

Scanner handshake: `PING` → `PROSPECTOR-SCANNER/2`.
The app sends `CODEX2 <5-hour remaining> <today tokens> <7-day remaining>` followed by a newline.
Each field may independently be `-1` (unknown). The scanner acknowledges `OK`
and renders unavailable fields as `--` while updating all known fields.
Zero remains a real value; it is never used as a substitute for missing data.

This scanner command is deliberately separate from the Cube CODEX2 protocol
(which has a different field order and includes freshness/lease fields).

Legacy `CODEX <remaining> <tokens> [weekly remaining]` frames remain accepted.
The new app also recognizes v1 scanners and uses the legacy frame when its
required values are known. Unknown values require upgrading that scanner;
they must not be replaced with fabricated quota or token totals.

The 15-minute quota freshness rule is unchanged. This fix keeps synchronization
working with unavailable quota; it does not manufacture fresh account data.

Validation:

```sh
cd prospector-codex-macos
swift test
```

Firmware parser regression test (from workspace root):

```sh
cc -std=c11 -Wall -Wextra -Werror prospector-zmk-module/tests/scanner_host_protocol_test.c -o /tmp/scanner_host_protocol_test
/tmp/scanner_host_protocol_test
```


## Optional KuroCat Studio agent channel

Native app opt-in: `prospector.agentSync` (default false). Requires both background and scanner sync.
Discover the identifier `s7venyoung__agent_status` with the existing Studio subsystem list.
This is independent of both the legacy Scanner text protocol and `s7venyoung__codex_metrics`.

Custom CallRequest payload: protobuf `uint32 state = 1; uint32 ttl_ms = 2;`.
States: idle=0, thinking=1, working=2, waiting=3, done=4, error=5.
The bridge sends `[0x08, state, 0x10, 0xf0, 0x2e]` (TTL 6000 ms) on changes and every two seconds.
The custom CallResponse payload must acknowledge `[0x08, 0x01]` (`bool accepted = 1`).
Only a matching Studio request ID and accepted acknowledgement counts as success;
notifications and rejected/absent acknowledgements do not. Subsystem index zero is valid.
The app does not persist AI state in firmware settings or modify keyboard WPM.
Unsupported legacy firmware is probed with backoff; original quota/dashboard sync remains available.


### Existing quota channel and KuroCat Studio cards

KuroCat Night/Day reuse `s7venyoung__codex_metrics`; there is no second quota channel.
`Request.set_metrics` wraps the existing metric fields once: used5h=1, tokens=2,
updatedAt=3, reset5hMinutes=4, used7d=5. Optional field 6 carries remaining seconds
until the official secondary window resets. It forwards `Snapshot.secondary.resetsAt`
from the existing Codex account read; no new API/credentials or quota collection is used.
Old firmware ignores field 6; old companion versions leave weekly reset unknown.
The scanner expires quota display data after 90 seconds without a refresh. Percentage
zero remains a real zero; unsupported/absent values render `--`.
