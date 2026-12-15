# ZigCacheCleaner

A `.zig-cache` cleanup tool written in Zig. It looks for `.zig-cache` folders in the current directory or its immediate child directories, removes everything inside them, and keeps only the empty `.zig-cache` directory itself.

## Behavior

- `.zig-cache` in the current directory is checked first:
  - If it exists, only its contents are removed and child directories are not scanned for caches.
  - If it does not exist, the direct child directories of the current directory are checked, and any `.zig-cache` directories found in them are cleaned.
- Only one level below the target directory is scanned; deeper `.zig-cache` directories are left untouched.
- Symbolic links and directory junctions are not followed when searching for or cleaning caches.
- Cleaning removes every top-level file and subdirectory inside `.zig-cache` (including hidden entries). The `.zig-cache` directory itself is kept as an empty directory.
- Every `.zig-cache` directory found and its processing status are printed while the tool runs, followed by a summary at the end.
- If deleting one entry fails, the tool reports the error, continues with the remaining entries, and exits with a non-zero status code.

## Build

Requires Zig 0.17.1 (uses the `std.Io` interface).

```sh
zig build -Doptimize=ReleaseSafe
```

The executable is written to:

- Windows: `zig-out/bin/zig-cache-cleaner.exe`
- Linux/macOS: `zig-out/bin/zig-cache-cleaner`

## Usage

```text
Usage: zig-cache-cleaner [options] [directory]
```

If no directory is given, the current directory is used. For example, double-click `zig-cache-cleaner.exe` in a project root on Windows, or run it from a command line:

```sh
zig-cache-cleaner
zig-cache-cleaner D:\projects\my-project
zig-cache-cleaner --dry-run
```

Options:

| Option | Description |
| --- | --- |
| `-n`, `--dry-run` | Show what would be removed without deleting anything |
| `--pause` | Always wait for `Ctrl+C` after processing |
| `--no-pause` | Exit immediately after processing without waiting |
| `-h`, `--help` | Show help |
| `-V`, `--version` | Show version |
| `--` | End option parsing; remaining arguments are treated as directory paths |

Example output:

```text
Found: D:\projects\demo\a\.zig-cache
  Status: cleaned (3 entries removed)
Found: D:\projects\demo\b\.zig-cache
  Status: cleaned (1 entry removed)
Summary: processed 2 .zig-cache directories; removed 4 entries.
```

### Running by Double-Click on Windows

In an interactive terminal (including the console window opened when the executable is double-clicked on Windows), the tool prints the following after cleaning finishes:

```text
Done. Press Ctrl+C to exit...
```

The window stays open until `Ctrl+C` is pressed, so the found directories and processing results remain visible. When stdout is redirected (for example, in a pipe or a script), the tool does not wait. You can also control this behavior explicitly with `--no-pause` or `--pause`.

## Exit Codes

| Exit code | Meaning |
| --- | --- |
| `0` | Success, including when no `.zig-cache` directory was found |
| `1` | An error occurred while scanning or deleting |
| `2` | Invalid command-line arguments |

## Test

```sh
zig build test
```
