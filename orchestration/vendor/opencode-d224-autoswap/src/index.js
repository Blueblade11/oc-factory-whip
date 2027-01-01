import { Plugin } from "@opencode/plugin"
import { setup } from "./setup.js"

// Server plugin entry (T1090 / #1066, D-224). Uses the same Plugin.define
// contract as the other vendored OpenCode v2 plugins; the loader resolves
// `@opencode/plugin` for locally loaded packages.
export default Plugin.define({
  id: "opencode-d224-autoswap",
  setup,
})
