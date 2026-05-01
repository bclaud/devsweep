## devsweep — Fast dev bloat scanner with rmlint-style cleanup script
##
## Scans directories for common development dependency and cache directories
## (node_modules, venv, __pycache__, target/, etc.), computes their sizes in
## parallel, and generates a shell script for safe, reviewable deletion.

import std/[os, strutils, strformat, algorithm, sequtils, times,
            terminal, atomics, cpuinfo, tables, sets]

when compileOption("threads"):
  import std/threadpool

const
  Version = "0.1.0"
  DefaultOutput = "devsweep_clean.sh"
  DefaultMinSize: int64 = 1_048_576  # 1 MB

# ---------------------------------------------------------------------------
# Bloat pattern definitions
# ---------------------------------------------------------------------------

type
  MatchKind = enum
    mkAlways     ## Always a bloat directory by name alone
    mkSibling    ## Only bloat if a specific sibling file exists in parent
    mkContains   ## Only bloat if the directory itself contains a specific file

  BloatPattern = object
    dirName: string
    kind: MatchKind
    siblingFile: string   ## Used for mkSibling (checked in parent) and mkContains (checked inside)
    category: string

const Patterns: seq[BloatPattern] = @[
  # ── Node.js / JavaScript ──────────────────────────────────────────────
  BloatPattern(dirName: "node_modules",    kind: mkAlways, category: "node"),
  BloatPattern(dirName: "bower_components", kind: mkAlways, category: "node"),
  BloatPattern(dirName: ".next",           kind: mkAlways, category: "node"),
  BloatPattern(dirName: ".nuxt",           kind: mkAlways, category: "node"),
  BloatPattern(dirName: ".turbo",          kind: mkAlways, category: "node"),
  BloatPattern(dirName: ".parcel-cache",   kind: mkAlways, category: "node"),
  BloatPattern(dirName: ".svelte-kit",     kind: mkAlways, category: "node"),
  BloatPattern(dirName: ".angular",        kind: mkAlways, category: "node"),
  BloatPattern(dirName: ".cache",          kind: mkSibling, siblingFile: "package.json", category: "node"),

  # ── Python ────────────────────────────────────────────────────────────
  BloatPattern(dirName: "__pycache__",     kind: mkAlways, category: "python"),
  BloatPattern(dirName: ".venv",           kind: mkAlways, category: "python"),
  BloatPattern(dirName: "venv",            kind: mkContains, siblingFile: "pyvenv.cfg", category: "python"),
  BloatPattern(dirName: ".tox",            kind: mkAlways, category: "python"),
  BloatPattern(dirName: ".nox",            kind: mkAlways, category: "python"),
  BloatPattern(dirName: ".mypy_cache",     kind: mkAlways, category: "python"),
  BloatPattern(dirName: ".pytest_cache",   kind: mkAlways, category: "python"),
  BloatPattern(dirName: ".ruff_cache",     kind: mkAlways, category: "python"),
  BloatPattern(dirName: ".hypothesis",     kind: mkAlways, category: "python"),

  # ── Rust ──────────────────────────────────────────────────────────────
  BloatPattern(dirName: "target", kind: mkSibling, siblingFile: "Cargo.toml", category: "rust"),

  # ── Java / Kotlin / Scala ─────────────────────────────────────────────
  BloatPattern(dirName: "target",   kind: mkSibling, siblingFile: "pom.xml",        category: "java"),
  BloatPattern(dirName: ".gradle",  kind: mkAlways,                                  category: "java"),
  BloatPattern(dirName: "build",    kind: mkSibling, siblingFile: "build.gradle",    category: "java"),
  BloatPattern(dirName: "build",    kind: mkSibling, siblingFile: "build.gradle.kts", category: "kotlin"),

  # ── Go ────────────────────────────────────────────────────────────────
  BloatPattern(dirName: "vendor", kind: mkSibling, siblingFile: "go.mod", category: "go"),

  # ── PHP ───────────────────────────────────────────────────────────────
  BloatPattern(dirName: "vendor", kind: mkSibling, siblingFile: "composer.json", category: "php"),

  # ── iOS / macOS ───────────────────────────────────────────────────────
  BloatPattern(dirName: "Pods", kind: mkSibling, siblingFile: "Podfile", category: "ios"),

  # ── Dart / Flutter ────────────────────────────────────────────────────
  BloatPattern(dirName: ".dart_tool",  kind: mkAlways,                                category: "dart"),
  BloatPattern(dirName: "build",       kind: mkSibling, siblingFile: "pubspec.yaml",  category: "dart"),

  # ── Zig ───────────────────────────────────────────────────────────────
  BloatPattern(dirName: "zig-cache", kind: mkAlways, category: "zig"),
  BloatPattern(dirName: "zig-out",   kind: mkAlways, category: "zig"),

  # ── Elixir ────────────────────────────────────────────────────────────
  BloatPattern(dirName: "_build", kind: mkSibling, siblingFile: "mix.exs", category: "elixir"),
  BloatPattern(dirName: "deps",   kind: mkSibling, siblingFile: "mix.exs", category: "elixir"),

  # ── .NET / C# ─────────────────────────────────────────────────────────
  BloatPattern(dirName: "bin",  kind: mkSibling, siblingFile: "*.csproj", category: "dotnet"),
  BloatPattern(dirName: "obj",  kind: mkSibling, siblingFile: "*.csproj", category: "dotnet"),

  # ── Package manager caches (home-level) ───────────────────────────────
  BloatPattern(dirName: ".npm",         kind: mkAlways, category: "cache"),
  BloatPattern(dirName: ".pnpm-store",  kind: mkAlways, category: "cache"),
  BloatPattern(dirName: ".pub-cache",   kind: mkAlways, category: "cache"),
]

## Directories we should never descend into (not bloat themselves, just skip)
const SkipDirs = [".git", ".hg", ".svn", "proc", "sys", "dev"]

# ---------------------------------------------------------------------------
# Types
# ---------------------------------------------------------------------------

type
  BloatEntry = object
    path: string
    size: int64
    category: string

  Config = object
    roots: seq[string]
    outputPath: string
    dryRun: bool
    minSize: int64
    noColor: bool
    jobs: int

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc formatSize(bytes: int64): string =
  ## Human-readable size string.
  const units = ["B", "KB", "MB", "GB", "TB"]
  var val = bytes.float64
  var idx = 0
  while val >= 1024.0 and idx < units.high:
    val /= 1024.0
    inc idx
  if idx == 0:
    return &"{bytes} B"
  else:
    return &"{val:.1f} {units[idx]}"

proc dirSizeDu(path: string): int64 =
  ## Compute directory size using the fast POSIX nftw-based approach:
  ## walk the directory ourselves using Nim's walkDirRec.
  ## This avoids spawning a process per directory.
  result = 0
  try:
    for f in walkDirRec(path, yieldFilter = {pcFile, pcLinkToFile}):
      try:
        result += getFileSize(f)
      except OSError:
        discard
  except OSError:
    discard

proc hasSiblingFile(parentDir, pattern: string): bool =
  ## Check if parentDir contains a file matching `pattern`.
  ## Supports simple glob: if pattern starts with *, use suffix match.
  if pattern.startsWith("*"):
    let suffix = pattern[1..^1]  # e.g. ".csproj"
    try:
      for kind, path in walkDir(parentDir):
        if kind in {pcFile, pcLinkToFile}:
          if path.endsWith(suffix):
            return true
    except OSError:
      discard
    return false
  else:
    return fileExists(parentDir / pattern)

# ---------------------------------------------------------------------------
# Build a lookup table for O(1) name matching
# ---------------------------------------------------------------------------

proc buildPatternTable(): Table[string, seq[BloatPattern]] =
  ## Group patterns by dirName for O(1) lookup.
  result = initTable[string, seq[BloatPattern]]()
  for p in Patterns:
    if p.dirName in result:
      result[p.dirName].add p
    else:
      result[p.dirName] = @[p]

## Build skip-dirs as a HashSet for O(1) lookup
let SkipDirSet = toHashSet(SkipDirs)

# ---------------------------------------------------------------------------
# Fast scanner — single-threaded walk with pruning, then parallel size calc
# ---------------------------------------------------------------------------

proc scanForBloat(roots: seq[string], minSize: int64, noColor: bool, jobs: int): seq[BloatEntry] =
  ## Walk roots, find bloat directories, compute sizes, return sorted results.

  # Build name lookup (O(1) hash table)
  let ptable = buildPatternTable()

  # Phase 1: Find all candidate bloat dirs (fast — no size computation)
  var candidates: seq[(string, string)] = @[]  # (path, category)
  var dirsScanned: int64 = 0

  proc walkTree(root: string) =
    ## Custom recursive walk with pruning. Uses an explicit stack with depth
    ## tracking. Skips symlink directories to avoid infinite loops.
    var stack: seq[(string, int)] = @[(root, 0)]
    const MaxDepth = 40  # Reasonable limit to avoid pathological trees

    while stack.len > 0:
      let (dir, depth) = stack.pop()
      inc dirsScanned

      if depth > MaxDepth:
        continue

      # Progress indicator every 10000 dirs
      if dirsScanned mod 10000 == 0 and not noColor:
        stdout.write(&"\r\x1b[K  Scanning... {dirsScanned} directories examined, {candidates.len} bloat dirs found")
        stdout.flushFile()

      try:
        for kind, path in os.walkDir(dir):
          # Only process real directories — skip symlinks to avoid loops
          if kind != pcDir:
            continue

          let name = lastPathPart(path)

          # Skip VCS / system dirs (O(1) HashSet lookup)
          if name in SkipDirSet:
            continue

          # O(1) hash table lookup for pattern match
          if name in ptable:
            var matched = false
            for pm in ptable[name]:
              case pm.kind
              of mkAlways:
                candidates.add (path, pm.category)
                matched = true
                break
              of mkSibling:
                if hasSiblingFile(dir, pm.siblingFile):
                  candidates.add (path, pm.category)
                  matched = true
                  break
              of mkContains:
                if hasSiblingFile(path, pm.siblingFile):
                  candidates.add (path, pm.category)
                  matched = true
                  break
            if matched:
              continue  # Don't recurse into bloat dirs

          # Recurse into non-bloat directories
          stack.add (path, depth + 1)
      except OSError:
        discard

  for root in roots:
    let absRoot = expandTilde(root).absolutePath()
    if not dirExists(absRoot):
      stderr.writeLine(&"Warning: {absRoot} does not exist, skipping")
      continue
    walkTree(absRoot)

  if not noColor:
    stdout.write(&"\r\x1b[K  Scan complete: {dirsScanned} directories examined, {candidates.len} bloat dirs found\n")
    stdout.flushFile()

  # Phase 2: Compute sizes (parallel using threads)
  if candidates.len == 0:
    return @[]

  if not noColor:
    stdout.write(&"  Computing sizes for {candidates.len} directories...\n")
    stdout.flushFile()

  # We'll use a simple thread pool approach
  var entries = newSeq[BloatEntry](candidates.len)

  # Compute sizes — use batched approach with threads
  # For simplicity and portability, we do a chunked parallel computation
  when compileOption("threads"):
    proc computeSize(path: string): int64 {.gcsafe.} =
      return dirSizeDu(path)

    var futures = newSeq[FlowVar[int64]](candidates.len)
    for i in 0 ..< candidates.len:
      futures[i] = spawn computeSize(candidates[i][0])

    var completed: Atomic[int]
    completed.store(0)

    for i in 0 ..< candidates.len:
      let size = ^futures[i]
      entries[i] = BloatEntry(
        path: candidates[i][0],
        size: size,
        category: candidates[i][1]
      )
      let c = completed.fetchAdd(1) + 1
      if c mod 50 == 0 and not noColor:
        stdout.write(&"\r\x1b[K  Sized {c}/{candidates.len} directories...")
        stdout.flushFile()
  else:
    for i in 0 ..< candidates.len:
      entries[i] = BloatEntry(
        path: candidates[i][0],
        size: dirSizeDu(candidates[i][0]),
        category: candidates[i][1]
      )
      if (i + 1) mod 50 == 0 and not noColor:
        stdout.write(&"\r\x1b[K  Sized {i+1}/{candidates.len} directories...")
        stdout.flushFile()

  if not noColor:
    stdout.write(&"\r\x1b[K  Sized {candidates.len}/{candidates.len} directories.\n")
    stdout.flushFile()

  # Filter by minimum size
  result = entries.filterIt(it.size >= minSize)

  # Sort by size descending
  result.sort(proc(a, b: BloatEntry): int = cmp(b.size, a.size))

# ---------------------------------------------------------------------------
# Script generation
# ---------------------------------------------------------------------------

proc generateScript(entries: seq[BloatEntry], outputPath: string, noColor: bool) =
  ## Generate a rmlint-style bash cleanup script.
  let now = now().format("yyyy-MM-dd HH:mm:ss")
  var totalSize: int64 = 0
  for e in entries:
    totalSize += e.size

  var script = ""

  # Header
  script.add "#!/usr/bin/env bash\n"
  script.add "# ============================================================================\n"
  script.add &"# devsweep v{Version} — Generated on {now}\n"
  script.add "# ============================================================================\n"
  script.add &"# Total reclaimable: {formatSize(totalSize)} across {entries.len} directories\n"
  script.add "#\n"
  script.add "# REVIEW this script before running it!\n"
  script.add "# Comment out (prefix with #) any lines you want to KEEP.\n"
  script.add "#\n"
  script.add "# Usage:\n"
  script.add &"#   bash {outputPath}              # Execute deletions\n"
  script.add &"#   bash {outputPath} --dry-run    # Preview what would be deleted\n"
  script.add &"#   bash {outputPath} -n           # Same as --dry-run\n"
  script.add "# ============================================================================\n"
  script.add "\n"
  script.add "set -euo pipefail\n"
  script.add "\n"
  script.add "# Colors\n"
  script.add "RED='\\033[0;31m'; GREEN='\\033[0;32m'; YELLOW='\\033[1;33m'; CYAN='\\033[0;36m'; NC='\\033[0m'\n"
  script.add "\n"
  script.add "DRY_RUN=false\n"
  script.add "DELETED=0\n"
  script.add "SKIPPED=0\n"
  script.add "TOTAL_FREED=0\n"
  script.add "\n"
  script.add "for arg in \"$@\"; do\n"
  script.add "  case \"$arg\" in\n"
  script.add "    --dry-run|-n) DRY_RUN=true ;;\n"
  script.add "  esac\n"
  script.add "done\n"
  script.add "\n"
  script.add "if $DRY_RUN; then\n"
  script.add "  echo -e \"${YELLOW}=== DRY RUN MODE — nothing will be deleted ===${NC}\"\n"
  script.add "else\n"
  script.add "  echo -e \"${RED}=== DELETION MODE — directories will be permanently removed ===${NC}\"\n"
  script.add "  echo \"Press Ctrl+C within 5 seconds to abort...\"\n"
  script.add "  sleep 5\n"
  script.add "fi\n"
  script.add "\n"
  script.add "echo \"\"\n"
  script.add "\n"
  script.add "handle_rm() {\n"
  script.add "  local target=\"$1\"\n"
  script.add "  local size=\"$2\"\n"
  script.add "  local category=\"$3\"\n"
  script.add "  local size_bytes=\"$4\"\n"
  script.add "\n"
  script.add "  if [[ ! -d \"$target\" ]]; then\n"
  script.add "    echo -e \"  ${YELLOW}[SKIP]${NC} Already removed: $target\"\n"
  script.add "    ((SKIPPED++)) || true\n"
  script.add "    return\n"
  script.add "  fi\n"
  script.add "\n"
  script.add "  if $DRY_RUN; then\n"
  script.add "    echo -e \"  ${CYAN}[DRY RUN]${NC} Would remove: $target ($size) [$category]\"\n"
  script.add "  else\n"
  script.add "    echo -e \"  ${GREEN}[DELETE]${NC} $target ($size) [$category]\"\n"
  script.add "    rm -rf \"$target\"\n"
  script.add "    ((DELETED++)) || true\n"
  script.add "    TOTAL_FREED=$((TOTAL_FREED + size_bytes))\n"
  script.add "  fi\n"
  script.add "}\n"
  script.add "\n"

  # Group by category for readability
  var categories: seq[string] = @[]
  for e in entries:
    if e.category notin categories:
      categories.add e.category

  for cat in categories:
    let catEntries = entries.filterIt(it.category == cat)
    var catTotal: int64 = 0
    for e in catEntries:
      catTotal += e.size
    script.add &"# ── [{cat}] {catEntries.len} directories, {formatSize(catTotal)} ──\n"
    for e in catEntries:
      script.add &"handle_rm '{e.path.replace(\"'\", \"'\\''\")}' '{formatSize(e.size)}' '{e.category}' '{e.size}'\n"
    script.add "\n"

  # Footer / summary
  script.add "echo \"\"\n"
  script.add "echo \"============================================================================\"\n"
  script.add "if $DRY_RUN; then\n"
  script.add &"  echo -e \"${{YELLOW}}DRY RUN complete.${{NC}} {entries.len} directories found, {formatSize(totalSize)} reclaimable.\"\n"
  script.add "  echo \"Run without --dry-run to delete.\"\n"
  script.add "else\n"
  script.add "  # Format freed space using pure bash (no bc dependency)\n"
  script.add "  if (( TOTAL_FREED >= 1073741824 )); then\n"
  script.add "    WHOLE=$((TOTAL_FREED / 1073741824))\n"
  script.add "    FRAC=$(( (TOTAL_FREED % 1073741824) * 10 / 1073741824 ))\n"
  script.add "    FREED_FMT=\"${WHOLE}.${FRAC} GB\"\n"
  script.add "  elif (( TOTAL_FREED >= 1048576 )); then\n"
  script.add "    WHOLE=$((TOTAL_FREED / 1048576))\n"
  script.add "    FRAC=$(( (TOTAL_FREED % 1048576) * 10 / 1048576 ))\n"
  script.add "    FREED_FMT=\"${WHOLE}.${FRAC} MB\"\n"
  script.add "  elif (( TOTAL_FREED >= 1024 )); then\n"
  script.add "    WHOLE=$((TOTAL_FREED / 1024))\n"
  script.add "    FRAC=$(( (TOTAL_FREED % 1024) * 10 / 1024 ))\n"
  script.add "    FREED_FMT=\"${WHOLE}.${FRAC} KB\"\n"
  script.add "  else\n"
  script.add "    FREED_FMT=\"${TOTAL_FREED} bytes\"\n"
  script.add "  fi\n"
  script.add "  echo -e \"${GREEN}Done!${NC} Deleted $DELETED directories, freed ~$FREED_FMT. Skipped $SKIPPED.\"\n"
  script.add "fi\n"
  script.add "echo \"============================================================================\"\n"

  writeFile(outputPath, script)

  # Make executable
  setFilePermissions(outputPath,
    {fpUserRead, fpUserWrite, fpUserExec,
     fpGroupRead, fpGroupExec,
     fpOthersRead, fpOthersExec})

# ---------------------------------------------------------------------------
# Pretty-print results
# ---------------------------------------------------------------------------

proc padRight(s: string, width: int): string =
  if s.len >= width: return s
  return s & ' '.repeat(width - s.len)

proc padLeft(s: string, width: int): string =
  if s.len >= width: return s
  return ' '.repeat(width - s.len) & s

proc printResults(entries: seq[BloatEntry], noColor: bool) =
  if entries.len == 0:
    echo "\n  No dev bloat directories found above the minimum size threshold."
    return

  var totalSize: int64 = 0
  for e in entries:
    totalSize += e.size

  echo ""
  let totalStr = formatSize(totalSize)
  if noColor:
    echo "  Found " & $entries.len & " bloat directories totaling " & totalStr & ":"
  else:
    echo "  \x1b[1mFound " & $entries.len & " bloat directories totaling \x1b[31m" & totalStr & "\x1b[0m\x1b[1m:\x1b[0m"
  echo ""

  # Print top entries (max 40 in terminal, all in script)
  let showCount = min(entries.len, 40)
  for i in 0 ..< showCount:
    let e = entries[i]
    let sizeStr = padLeft(formatSize(e.size), 10)
    let catStr = padRight("[" & e.category & "]", 10)
    if noColor:
      echo "    " & sizeStr & "  " & catStr & "  " & e.path
    else:
      echo "    \x1b[33m" & sizeStr & "\x1b[0m  \x1b[36m" & catStr & "\x1b[0m  " & e.path

  if entries.len > showCount:
    echo "    ... and " & $(entries.len - showCount) & " more"

  echo ""

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

proc printHelp() =
  echo &"devsweep v{Version} — Fast dev bloat scanner"
  echo ""
  echo "USAGE:"
  echo "    devsweep [OPTIONS] <PATH...>"
  echo ""
  echo "ARGUMENTS:"
  echo "    <PATH...>           Directories to scan (required)"
  echo ""
  echo "OPTIONS:"
  echo "    -o, --output FILE   Output script path [default: devsweep_clean.sh]"
  echo "    -n, --dry-run       Print findings only, don't generate script"
  echo "    -j, --jobs N        Parallel jobs for size calculation [default: CPU count]"
  echo "    --min-size SIZE     Minimum dir size to report in bytes [default: 1048576 (1MB)]"
  echo "    --no-color          Disable colored output"
  echo "    -h, --help          Show this help"
  echo ""
  echo "EXAMPLES:"
  echo "    devsweep ~/projects"
  echo "    devsweep -o cleanup.sh ~/code ~/work"
  echo "    devsweep --dry-run ~"
  echo "    devsweep --min-size 10485760 ~/projects   # only dirs > 10MB"
  echo ""

proc main() =
  var cfg = Config(
    roots: @[],
    outputPath: DefaultOutput,
    dryRun: false,
    minSize: DefaultMinSize,
    noColor: not stdout.isatty(),
    jobs: countProcessors(),
  )

  # Parse CLI using raw args for reliable space-separated option values
  let args = commandLineParams()
  var i = 0
  while i < args.len:
    let arg = args[i]
    if arg in ["-h", "--help"]:
      printHelp()
      quit(0)
    elif arg in ["-n", "--dry-run"]:
      cfg.dryRun = true
    elif arg == "--no-color":
      cfg.noColor = true
    elif arg in ["-o", "--output"]:
      inc i
      if i >= args.len:
        stderr.writeLine("Error: -o/--output requires a file path argument")
        quit(1)
      cfg.outputPath = args[i]
    elif arg.startsWith("-o=") or arg.startsWith("--output="):
      cfg.outputPath = arg.split('=', 1)[1]
    elif arg in ["-j", "--jobs"]:
      inc i
      if i >= args.len:
        stderr.writeLine("Error: -j/--jobs requires a numeric argument")
        quit(1)
      cfg.jobs = parseInt(args[i])
    elif arg.startsWith("-j=") or arg.startsWith("--jobs="):
      cfg.jobs = parseInt(arg.split('=', 1)[1])
    elif arg == "--min-size":
      inc i
      if i >= args.len:
        stderr.writeLine("Error: --min-size requires a numeric argument")
        quit(1)
      cfg.minSize = parseBiggestInt(args[i])
    elif arg.startsWith("--min-size="):
      cfg.minSize = parseBiggestInt(arg.split('=', 1)[1])
    elif arg.startsWith("-"):
      stderr.writeLine("Unknown option: " & arg)
      quit(1)
    else:
      cfg.roots.add arg
    inc i

  if cfg.roots.len == 0:
    stderr.writeLine("Error: No scan paths provided. Use -h for help.")
    quit(1)

  # Banner
  if not cfg.noColor:
    echo ""
    echo &"  \x1b[1mdevsweep v{Version}\x1b[0m — scanning for dev bloat..."
    echo &"  Roots: {cfg.roots.join(\", \")}"
    echo &"  Min size: {formatSize(cfg.minSize)}"
    echo &"  Threads: {cfg.jobs}"
    echo ""
  else:
    echo &"devsweep v{Version}"
    echo &"Scanning: {cfg.roots.join(\", \")}"
    echo ""

  let t0 = cpuTime()

  # Scan
  let entries = scanForBloat(cfg.roots, cfg.minSize, cfg.noColor, cfg.jobs)

  let elapsed = cpuTime() - t0

  # Print results
  printResults(entries, cfg.noColor)

  if not cfg.noColor:
    echo &"  \x1b[2mCompleted in {elapsed:.2f}s\x1b[0m"
  else:
    echo &"Completed in {elapsed:.2f}s"
  echo ""

  # Generate script
  if not cfg.dryRun and entries.len > 0:
    generateScript(entries, cfg.outputPath, cfg.noColor)
    if not cfg.noColor:
      echo &"  \x1b[1mScript written to: \x1b[32m{cfg.outputPath}\x1b[0m"
      echo ""
      echo &"  Review the script, then run:"
      echo &"    bash {cfg.outputPath} --dry-run   # preview"
      echo &"    bash {cfg.outputPath}              # delete"
    else:
      echo &"Script written to: {cfg.outputPath}"
      echo &"Run: bash {cfg.outputPath} --dry-run"
    echo ""
  elif cfg.dryRun:
    if not cfg.noColor:
      echo "  \x1b[2m(Dry-run mode — no script generated)\x1b[0m"
    else:
      echo "(Dry-run mode — no script generated)"
    echo ""

when isMainModule:
  main()
