// Programs a plugin starts (plugin.json permissions.process, host.spawn in
// MyGo Music's internal/plugin/host.go). A phone or a browser can't start
// programs; a relay that has them can (relay/exec.go). Pure: no IO.

/// MyGo Music's Programs.Allows (internal/plugin/plugin.go), as on Linux and
/// macOS: [command], a path already resolved from the plugin's folder [dir]
/// or a bare name, is one of [declared]. A path only matches a path and a
/// name a name; patterns match as Go's filepath.Match does; "*" is any.
bool programsAllow(List<String> declared, String dir, String command) {
  final bare = !command.contains('/') && !command.contains(r'\');
  if (!bare) command = _clean(command);
  for (var pattern in declared) {
    if (pattern == '*') return true;
    final patternIsPath = pattern.contains('/') || pattern.contains(r'\');
    if (patternIsPath == bare) continue;
    if (!bare && !pattern.startsWith('/')) pattern = _clean('$dir/$pattern');
    if (globMatch(pattern, command)) return true;
  }
  return false;
}

/// The program [command] names for host.spawn: a path with a slash that
/// isn't absolute is from the plugin's folder [dir], as the desktop has it.
String resolveSpawnCommand(String dir, String command) {
  if (!command.startsWith('/') && (command.contains('/') || command.contains(r'\'))) return _clean('$dir/$command');
  return command;
}

String _clean(String p) {
  final abs = p.startsWith('/');
  final out = <String>[];
  for (final part in p.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (out.isNotEmpty && out.last != '..') {
        out.removeLast();
      } else if (!abs) {
        out.add('..');
      }
      continue;
    }
    out.add(part);
  }
  final s = out.join('/');
  return abs ? '/$s' : (s.isEmpty ? '.' : s);
}

/// Go's filepath.Match for the patterns plugins write: * (not across /), ?,
/// and [...] classes.
bool globMatch(String pattern, String name) {
  bool match(int p, int n) {
    while (p < pattern.length) {
      final c = pattern[p];
      if (c == '*') {
        for (var k = n; k <= name.length; k++) {
          if (k > n && name[k - 1] == '/') break;
          if (match(p + 1, k)) return true;
        }
        return false;
      }
      if (n >= name.length || name[n] == '/' && c != '/') return false;
      if (c == '?') {
        p++;
        n++;
        continue;
      }
      if (c == '[') {
        final end = pattern.indexOf(']', p + 1);
        if (end < 0) return false;
        var body = pattern.substring(p + 1, end);
        final negate = body.startsWith('^');
        if (negate) body = body.substring(1);
        var hit = false;
        for (var i = 0; i < body.length; i++) {
          if (i + 2 < body.length && body[i + 1] == '-') {
            if (name.codeUnitAt(n) >= body.codeUnitAt(i) && name.codeUnitAt(n) <= body.codeUnitAt(i + 2)) hit = true;
            i += 2;
          } else if (body[i] == name[n]) {
            hit = true;
          }
        }
        if (hit == negate) return false;
        p = end + 1;
        n++;
        continue;
      }
      if (c == r'\' && p + 1 < pattern.length) {
        if (pattern[p + 1] != name[n]) return false;
        p += 2;
        n++;
        continue;
      }
      if (c != name[n]) return false;
      p++;
      n++;
    }
    return n == name.length;
  }

  return match(0, 0);
}

/// The programs [process] asks for, by name: ffmpeg for both "ffmpeg" and
/// "/opt/homebrew/bin/ffmpeg" (plugins list the places a program may be),
/// sorted. "*" stays "*" (any program); a helper in the plugin's own folder
/// (bin/helper-*) keeps its pattern's last part.
List<String> programNames(List<String> process) {
  final out = <String>{};
  for (final p in process) {
    final t = p.trim();
    if (t.isEmpty) continue;
    if (t == '*') {
      out.add('*');
      continue;
    }
    out.add(t.split(RegExp(r'[/\\]')).last);
  }
  return out.toList()..sort();
}

/// How a plugin's programs can run here.
enum ProgramSupport {
  /// It starts none: everything works on a phone.
  none,

  /// A relay this app is paired with has every program it names.
  relay,

  /// It needs programs nothing here can run: what uses them may not work.
  missing,
}

class ProgramNeeds {
  const ProgramNeeds(this.support, this.programs, this.missing);
  final ProgramSupport support;

  /// What it asks for, by name ([programNames]).
  final List<String> programs;

  /// Those the relay (if any) doesn't have.
  final List<String> missing;

  bool get needsPrograms => support != ProgramSupport.none;
}

/// Whether [process] (plugin.json's permissions.process) can run with a
/// relay that has [relayPrograms] (null: no relay). A plugin may name helper
/// programs of its own (a path inside its folder): a relay never runs those,
/// but since plugins list several places for one program, only names
/// matter here. "*" (any program) can't be promised by any relay.
ProgramNeeds programNeeds(List<String> process, {Set<String>? relayPrograms}) {
  final names = programNames(process);
  if (names.isEmpty) return const ProgramNeeds(ProgramSupport.none, [], []);
  final have = relayPrograms ?? const <String>{};
  final missing = [for (final n in names) if (n == '*' || !have.contains(n)) n];
  return ProgramNeeds(missing.isEmpty ? ProgramSupport.relay : ProgramSupport.missing, names, missing);
}
