---
description: Globally pause factory execution (release GPU memory for gaming)
---
Run the authoritative global pause control:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools/global-pause.ps1
```

This sets the durable shared pause state, prevents new dispatch/worker launches, reports in-flight work, and unloads the production model only when workers are safely idle. Does not kill processes or restart services.