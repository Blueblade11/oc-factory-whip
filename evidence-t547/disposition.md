# T547 disposition

Swap insertion point: tools/worker-dispatch-retry.ps1 Classify-Failure 429 branch (lines ~264-273).
On provider.rate-limit classification, Record-Worker429Event records the event (T549).
Sanctioned rotation: invoke tools/worker-model-select.ps1 (default advances cursor) to obtain next model; retry in-session with rotated model. No Basalt swaps. No duplicate sessions created by this path (T548 owns guard).
Pinned models protected: worker-model-select excludes cooling/pinned via registry+cooldown; no override except sanctioned rotation.
Tests: worker-429-detect-tests + worker-dispatch-retry-tests run.
Syntax-guard + BOM verified. No G7 paths touched.
PR references #513 (Part of #513 split 2/3), does not close.