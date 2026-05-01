# Package
version       = "0.1.0"
author        = "devsweep"
description   = "Fast scanner for dev dependency bloat (node_modules, venv, target, etc.) with rmlint-style cleanup script generation"
license       = "MIT"
srcDir        = "src"
bin           = @["devsweep"]

# Dependencies
requires "nim >= 2.0.0"
