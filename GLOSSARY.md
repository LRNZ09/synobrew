# synobrew

synobrew installs and repairs Homebrew on Synology DSM. DSM lacks some files that Homebrew
expects, and these are the words for how synobrew supplies them.

## Language

**System file**:
One of the two DSM paths that synobrew manages: `/usr/bin/ldd` and `/etc/os-release`.

**Shim**:
The file that synobrew writes at the path of a **System file**.

**Original**:
A file at the path of a **System file** that synobrew did not write.
_Avoid_: foreign, genuine, pre-existing, non-synobrew file

**Backup**:
A copy of an **Original**, made just before a **Shim** replaces it.
