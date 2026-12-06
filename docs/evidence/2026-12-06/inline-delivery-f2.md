# Inline inbox input contract

Butler stores the original inbox body before making one input offer to the recipient. The input policy selects the adapter, renders for its byte limit, and rechecks the exact session around the durable reservation. A proven pre-write refusal can render the same body for a different adapter under that reservation. The inbox processes the result and marks a full message read only after exact native confirmation. PTY submissions, previews, and uncertain outcomes remain unread.

| Loopback condition | Input at Codex | Recipient inbox |
| --- | --- | --- |
| Baseline `f70209f`, 512-byte native cap, pre-write refusal, 945-byte body | One PTY prompt with the preview footer | 945 bytes stored, unread |
| F2, same fixture | One PTY prompt with the original suffix | 945 bytes stored, unread |

Both runs used Remuda `d057653974bbac29b1e1ad4bc5645efb578d55fd` and Codex CLI `0.171.0` against a disposable local daemon and a loopback-only provider. The fixture injected the old capability limit and pre-write refusal. SQLite storage, PTY submission, and provider observation ran through the local application. Actual legacy helpers, remote routing, and interruption of the process between reservation and write are outside this observation.

The [policy regression](../../../tests/butler_notice_native.lua) covers the 512-to-2048-byte fallback, the same reservation across both adapters, and zero PTY submissions after an uncertain native response. The [SQLite acceptance](inline-delivery-f1.md) covers UTF-8 preview slicing, exact confirmation, manual pull, and request replay.

```sh
luajit tests/butler_notice_native.lua
luajit tests/butler_send_policy_closure.lua
bash tests/fast_tests.sh
```
