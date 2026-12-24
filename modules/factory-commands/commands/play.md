---
description: Resume factory execution after a global pause
---
Run the authoritative global resume control:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools/global-play.ps1
```

Only clears a deliberate global pause; restores inference via existing lifecycle; reports if not paused. Does not restart services.