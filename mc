#!/usr/bin/env python3
"""Minecraft server console over SSH.

  mc                      open the console
  mc gamerule pvp false   run one command and exit
"""
import asyncio
import json
import os
import re
import sys

DATA: str = os.path.join(os.path.dirname(os.path.realpath(__file__)), "commands.json")
CONFIG: str = os.path.expanduser("~/.config/mc/config.json")
HISTORY: str = os.path.expanduser("~/.config/mc/history")
SSH: list[str] = [
  "ssh", "-T",
  "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "LogLevel=ERROR",
  "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=3",
  "-o", "ControlMaster=auto", "-o", "ControlPath=~/.ssh/mc-%C", "-o", "ControlPersist=10m",
]
# Follows the server log and feeds our stdin to the server console.
REMOTE: str = """
f=/run/minecraft.stdin
systemctl is-active -q minecraft || { echo @@down; exit; }
[ -p $f ] || { echo @@nopipe; exit; }
tail -n0 -F SERVER_DIR/logs/latest.log 2>/dev/null & t=$!
sleep 0.03; echo @@up
while IFS= read -r line; do
  if [ -p $f ]; then printf '%s\\n' "$line" > $f; else echo "Not sent, the server is not running: $line"; fi
done
kill $t
"""

LOG: re.Pattern[str] = re.compile(r"\[(\d\d:\d\d:\d\d)\] \[[^\]]*/(\w+)\]: (.*)")
CONTROL: re.Pattern[str] = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")
ONLINE: re.Pattern[str] = re.compile(r"There are \d+ of a max of \d+ players online:(.*)")
NUMBER: re.Pattern[str] = re.compile(r"-?(\d+\.?\d*|\.\d+)")
COORD: re.Pattern[str] = re.compile(r"[~^]?-?\d*\.?\d*")

WIDTH: dict[str, int] = {"vec3": 3, "block_pos": 3, "vec2": 2, "column_pos": 2, "rotation": 2}
NUMERIC: set[str] = {"integer", "float", "double", "long"}
PLAYERISH: set[str] = {"entity", "score_holder", "game_profile"}
REGISTRY: dict[str, list[str]] = {
  "item_stack": ["item"], "item_predicate": ["item", "#item"],
  "block_state": ["block"], "block_predicate": ["block", "#block"],
  "particle": ["particle_type"], "function": ["function", "#function"],
  "loot_table": ["loot_table"], "loot_predicate": ["predicate"], "loot_modifier": ["item_modifier"],
  "dimension": ["dimension"], "dialog": ["dialog"],
}
FIXED: dict[str, list[str]] = {
  "bool": ["true", "false"],
  "gamemode": ["survival", "creative", "adventure", "spectator"],
  "time": ["1s", "10s", "1d", "20t"],
  "entity_anchor": ["eyes", "feet"],
  "operation": ["=", "+=", "-=", "*=", "/=", "%=", "<", ">", "><"],
  "swizzle": ["x", "y", "z", "xyz"],
  "color": "white gray dark_gray black red dark_red gold yellow green dark_green aqua dark_aqua blue dark_blue light_purple dark_purple reset".split(),
  "heightmap": ["world_surface", "motion_blocking", "motion_blocking_no_leaves", "ocean_floor"],
  "template_mirror": ["none", "front_back", "left_right"],
  "template_rotation": ["none", "clockwise_90", "counterclockwise_90", "180"],
  "scoreboard_slot": ["sidebar", "list", "below_name"],
  "objective_criteria": ["dummy", "trigger", "deathCount", "playerKillCount", "totalKillCount", "health", "xp", "level", "food", "air", "armor"],
  "item_slot": ["weapon.mainhand", "weapon.offhand", "armor.head", "armor.chest", "armor.legs", "armor.feet", "hotbar.0", "inventory.0", "enderchest.0", "container.0"],
}
FIXED["item_slots"] = FIXED["item_slot"] + ["hotbar.*", "inventory.*", "armor.*", "container.*"]
SELECTORS: dict[str, str] = {
  "@a": "all players", "@p": "nearest player", "@r": "random player",
  "@e": "all entities", "@n": "nearest entity", "@s": "self",
}
OPTIONS: list[str] = "type= limit= sort= distance= name= gamemode= tag= team= level= scores= nbt= x= y= z= dx= dy= dz= x_rotation= y_rotation= advancements= predicate=".split()

type Node = dict
type State = tuple[Node, int]  # node, words it still needs (-1: takes the rest of the line)
type Option = tuple[str, str]  # text, description


class Commands:
  def __init__(self) -> None:
    with open(DATA) as f:
      data: dict = json.load(f)
    self.root: Node = data["root"]
    self.ids: dict[str, list[str]] = data["ids"]
    self.players: set[str] = set()

  def children(self, node: Node) -> dict[str, Node]:
    if "c" in node:
      return node["c"]
    if "r" in node:
      return self.root["c"][node["r"]].get("c", {})
    return {} if "x" in node else self.root["c"]  # "execute ... run" starts over

  @staticmethod
  def split(text: str) -> list[str]:
    """Split on spaces that are outside brackets and quotes. The last word may be empty."""
    words: list[str] = [""]
    depth: int = 0
    quote: str = ""
    escaped: bool = False
    for ch in text:
      if quote:
        if escaped:
          escaped = False
        elif ch == "\\":
          escaped = True
        elif ch == quote:
          quote = ""
      elif ch in "\"'" and (depth or not words[-1]):
        quote = ch
      elif ch in "[{":
        depth += 1
      elif ch in "]}":
        depth = max(0, depth - 1)
      elif ch == " " and not depth:
        words.append("")
        continue
      words[-1] += ch
    return words

  @staticmethod
  def accepts(node: Node, word: str) -> bool:
    parser: str = node["p"]
    if parser in NUMERIC:
      if not NUMBER.fullmatch(word) or (parser in ("integer", "long") and "." in word):
        return False
      limits: dict = node.get("o", {})
      return limits.get("min", float("-inf")) <= float(word) <= limits.get("max", float("inf"))
    if parser in WIDTH:
      return bool(COORD.fullmatch(word))
    if parser in ("bool", "gamemode"):
      return word in FIXED[parser]
    return bool(word)

  def step(self, states: list[State], word: str) -> list[State]:
    result: list[State] = []
    for node, left in states:
      if left < 0:
        result.append((node, left))
      elif left > 0:
        if COORD.fullmatch(word) and word:
          result.append((node, left - 1))
      else:
        options: dict[str, Node] = self.children(node)
        if word in options and "p" not in options[word]:
          return [(options[word], 0)]
        for child in options.values():
          if "p" in child and self.accepts(child, word):
            greedy: bool = child["p"] == "message" or child.get("o", {}).get("type") == "greedy"
            result.append((child, -1 if greedy else WIDTH.get(child["p"], 1) - 1))
    return result

  def walk(self, words: list[str]) -> tuple[list[State], str]:
    """Follow finished words. Returns the states reached and the first bad word."""
    states: list[State] = [(self.root, 0)]
    for word in words:
      states = self.step(states, word)
      if not states:
        return [], word
    return states, ""

  def values(self, name: str, node: Node, word: str) -> tuple[int, list[Option]]:
    """Suggestions for an argument, and how many characters of the word to keep."""
    parser: str = node["p"]
    if parser in PLAYERISH:
      if word.startswith("@") and "[" in word:
        keep: int = max(word.rfind("["), word.rfind(",")) + 1
        part: str = word[keep:]
        lists: dict[str, list[str]] = {
          "type": self.ids["entity_type"] + self.ids["#entity_type"],
          "gamemode": FIXED["gamemode"],
          "sort": ["nearest", "furthest", "random", "arbitrary"],
        }
        key, equals, _ = part.partition("=")
        if not equals:
          return keep, [(o, "") for o in OPTIONS]
        keep += len(key) + 1
        keep += word[keep:keep + 1] == "!"
        return keep, [(v, "") for v in lists.get(key, [])]
      found: list[Option] = [(p, "online") for p in sorted(self.players)]
      if parser != "game_profile" or word.startswith("@"):
        only: str = "@aprs" if node.get("o", {}).get("type") == "players" else "@aprsen"
        found += [(s, d) for s, d in SELECTORS.items() if s[1] in only]
      return 0, found
    if parser in WIDTH:
      return 0, [(" ".join("~" * WIDTH[parser]), "here")]
    if parser in FIXED:
      return 0, [(v, "") for v in FIXED[parser]]
    keys: list[str] = REGISTRY.get(parser, [])
    registry: str = node.get("o", {}).get("registry", "").removeprefix("minecraft:")
    if registry:
      keys = [registry] + (["#" + registry] if "tag" in parser else [])
    elif parser == "resource_location" and name == "sound":
      keys = ["sound_event"]
    return 0, [(v, "") for k in keys for v in self.ids.get(k, [])]

  def suggest(self, text: str) -> tuple[str, list[Option]]:
    """Best matches for the word being typed, plus the part of it they replace."""
    *done, word = self.split(text)
    states, _ = self.walk(done)
    ranked: list[tuple[int, int, int, str, str]] = []
    typed: str = word
    seen: set[str] = set()
    for node, left in states:
      groups: list[tuple[int, list[Option]]] = []
      if left > 0:
        groups.append((0, [(" ".join("~" * left), "here")]))
      elif left == 0:
        options: dict[str, Node] = self.children(node)
        groups.append((0, [(n, "") for n, c in options.items() if "p" not in c]))
        groups += [self.values(n, c, word) for n, c in options.items() if "p" in c]
      for group, (keep, found) in enumerate(groups):
        part: str = word[keep:]
        query: str = simplify(part)
        for order, (value, note) in enumerate(found):
          if value in seen:
            continue
          rank: int = score(value, query)
          if rank >= 0:
            seen.add(value)
            typed = part
            ranked.append((rank, group, order, value, note))
    ranked.sort()
    return typed, [(value, note) for _, _, _, value, note in ranked[:200]]

  def hint(self, text: str) -> tuple[str, bool, str]:
    """What can come next, whether the line can run as it is, and the first bad word."""
    *done, word = self.split(text)
    states, bad = self.walk(done)
    if bad:
      return "", False, bad
    parts: list[str] = []
    for node, left in states:
      if left:
        continue
      options: dict[str, Node] = self.children(node)
      names: list[str] = [n for n, c in options.items() if "p" not in c]
      if names and node is not self.root and not word:
        parts.append(" | ".join(names[:6]) + (" | …" if len(names) > 6 else ""))
      parts += [describe(n, c) for n, c in options.items() if "p" in c]
    after: list[State] = self.step(states, word) if word else states
    ready: bool = any("x" in n and left <= 0 for n, left in after) and word.count("[") <= word.count("]") and word.count("{") <= word.count("}")
    if word and not after and not self.suggest(text)[1]:
      return " ".join(parts), False, word
    return "  ".join(dict.fromkeys(parts)), ready, ""


def simplify(text: str) -> str:
  return text.lower().removeprefix("minecraft:").replace("_", "")


def score(value: str, query: str) -> int:
  """0 exact, 1 starts with, 2 a later word starts with, 3 contains, -1 no match."""
  plain: str = simplify(value)
  if plain == query:
    return 0
  if plain.startswith(query):
    return 1
  if len(query) > 1 and any(simplify(value[m.end():]).startswith(query) for m in re.finditer(r"[_/.:#]", value)):
    return 2
  return 3 if len(query) > 1 and query in plain else -1


def describe(name: str, node: Node) -> str:
  parser: str = node["p"]
  limits: dict = node.get("o", {})
  kind: str = {"integer": "whole number", "float": "number", "double": "number", "bool": "true/false", "time": "ticks, or 5s, 1d"}.get(parser, "")
  low, high = limits.get("min"), limits.get("max")
  if parser in NUMERIC and low is not None:
    kind += f" {low:g}–{high:g}" if high is not None else f" ≥ {low:g}"
  return f"<{name}: {kind}>" if kind else f"<{name}>"


def clean(text: str) -> str:
  text = text.strip()
  return text[1:] if text.startswith("/") else text


def pretty(line: str) -> str:
  line = CONTROL.sub("", line)
  match: re.Match[str] | None = LOG.fullmatch(line)
  if not match:
    return f"\x1b[2m{line}\x1b[0m"
  clock, level, message = match.groups()
  color: str = {"WARN": "\x1b[33m", "ERROR": "\x1b[31m", "FATAL": "\x1b[31m"}.get(level, "")
  return f"\x1b[2m{clock}\x1b[0m {color}{message}\x1b[0m"


def load_config() -> dict[str, str]:
  try:
    with open(CONFIG) as f:
      config: dict[str, str] = json.load(f)
    config["host"]
    return config
  except (OSError, ValueError, KeyError, TypeError):
    sys.exit(f'Create {CONFIG} first, for example:\n{{"host": "pi@raspberrypi.local"}}')


async def connect() -> asyncio.subprocess.Process:
  config: dict[str, str] = load_config()
  key: list[str] = ["-i", os.path.expanduser(config["key"])] if config.get("key") else []
  remote: str = REMOTE.replace("SERVER_DIR", config.get("server_dir", "~/minecraft-server"))
  return await asyncio.create_subprocess_exec(
    *SSH, *key, config["host"], remote, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
    stderr=asyncio.subprocess.DEVNULL, limit=1 << 20,
  )


async def close(process: asyncio.subprocess.Process) -> None:
  if process.stdin:
    process.stdin.close()
  try:
    await asyncio.wait_for(process.wait(), 1)
  except TimeoutError:
    process.terminate()
    await process.wait()


PROBLEMS: dict[str, str] = {
  "@@down": "The Minecraft server is stopped.",
  "@@nopipe": "The Minecraft server needs one restart before it can take commands.",
}


async def run_once(command: str) -> int:
  process: asyncio.subprocess.Process = await connect()
  assert process.stdin and process.stdout
  first: str = (await process.stdout.readline()).decode().strip()
  if first != "@@up":
    print(PROBLEMS.get(first, "Can't reach the server. Is it on and are you on the same network?"), file=sys.stderr)
    await close(process)
    return 1
  process.stdin.write(command.encode() + b"\n")
  wait: float = 5
  try:
    while line := await asyncio.wait_for(process.stdout.readline(), wait):
      print(pretty(line.decode(errors="replace").rstrip("\n")))
      wait = 0.15
  except TimeoutError:
    pass
  await close(process)
  if wait == 5:
    print("Sent, but the server didn't answer.", file=sys.stderr)
    return 1
  return 0


async def console() -> None:
  from prompt_toolkit import PromptSession
  from prompt_toolkit.auto_suggest import AutoSuggestFromHistory
  from prompt_toolkit.completion import Completer, Completion
  from prompt_toolkit.history import FileHistory
  from prompt_toolkit.key_binding import KeyBindings
  from prompt_toolkit.patch_stdout import patch_stdout
  from prompt_toolkit.styles import Style

  commands: Commands = Commands()
  status: str = "connecting"
  process: asyncio.subprocess.Process | None = None

  class Suggestions(Completer):
    def get_completions(self, document, complete_event):
      text: str = document.text_before_cursor.lstrip().removeprefix("/")
      typed, found = commands.suggest(text)
      if len(found) == 1 and found[0][0] == typed:
        return
      for value, note in found:
        yield Completion(value, start_position=-len(typed), display_meta=note)

  keys: KeyBindings = KeyBindings()

  @keys.add("tab")
  def accept(event) -> None:
    buffer = event.current_buffer
    if buffer.complete_state and buffer.complete_state.current_completion:
      value: str = buffer.complete_state.current_completion.text
    else:
      text: str = buffer.document.text_before_cursor.lstrip().removeprefix("/")
      typed, found = commands.suggest(text)
      if not found:
        return
      value = found[0][0]
      buffer.delete_before_cursor(len(typed))
      buffer.insert_text(value, fire_event=False)
    buffer.complete_state = None
    if value.endswith("="):
      buffer.start_completion()
    else:
      buffer.insert_text(" ")

  def toolbar() -> list[tuple[str, str]]:
    text: str = session.default_buffer.document.text_before_cursor.lstrip().removeprefix("/")
    dot: str = "class:good" if status == "online" else "class:bad"
    parts: list[tuple[str, str]] = [(dot, " ● "), ("", status if status != "online" else f"{len(commands.players)} online")]
    if text:
      usage, ready, bad = commands.hint(text)
      if bad:
        parts.append(("class:bad", f"  ✗ {bad}"))
      if usage:
        parts.append(("", f"  {usage}"))
      if ready:
        parts.append(("class:good", "  ⏎ run"))
    else:
      parts.append(("", "  Tab complete   ↑ history   → accept   Ctrl-D quit"))
    return parts

  session: PromptSession[str] = PromptSession(
    [("class:arrow", "❯ ")],
    completer=Suggestions(),
    complete_while_typing=True,
    auto_suggest=AutoSuggestFromHistory(),
    history=FileHistory(HISTORY),
    key_bindings=keys,
    bottom_toolbar=toolbar,
    reserve_space_for_menu=8,
    style=Style.from_dict({
      "arrow": "ansigreen bold",
      "bottom-toolbar": "noreverse ansibrightblack",
      "good": "ansigreen",
      "bad": "ansired",
      "completion-menu": "bg:default",
      "completion-menu.completion": "bg:default fg:default",
      "completion-menu.completion.current": "bg:ansigreen fg:ansiblack noreverse",
      "completion-menu.meta.completion": "bg:default fg:ansibrightblack",
      "completion-menu.meta.completion.current": "bg:ansigreen fg:ansiblack",
      "scrollbar.background": "bg:default",
      "scrollbar.button": "bg:ansibrightblack",
    }),
  )
  waiting: list[str] = []

  def send(command: str) -> None:
    if status == "online" and process and process.stdin:
      process.stdin.write(command.encode() + b"\n")
    else:
      waiting.append(command)
      print(f"\x1b[2mWill run once connected ({status}).\x1b[0m")

  async def follow() -> None:
    nonlocal status, process
    while True:
      process = await connect()
      assert process.stdin and process.stdout
      quiet: bool = True  # hide the reply to our own "list"
      while raw := await process.stdout.readline():
        line: str = raw.decode(errors="replace").rstrip("\n")
        if line == "@@up":
          status = "online"
          process.stdin.write("".join(c + "\n" for c in ["list", *waiting]).encode())
          waiting.clear()
        elif line in PROBLEMS:
          status = PROBLEMS[line]
        else:
          match: re.Match[str] | None = LOG.fullmatch(line)
          message: str = match[3] if match else ""
          if online := ONLINE.fullmatch(message):
            commands.players = {p.strip() for p in online[1].split(",") if p.strip()}
            if quiet:
              quiet = False
              session.app.invalidate()
              continue
          elif moved := re.fullmatch(r"(\w+) (joined|left) the game", message):
            (commands.players.add if moved[2] == "joined" else commands.players.discard)(moved[1])
          print(pretty(line))
        session.app.invalidate()
      await process.wait()
      if status not in PROBLEMS.values() or process.returncode:
        status = "reconnecting" if status in ("online", "reconnecting") else "can't reach the server, retrying"
      session.app.invalidate()
      await asyncio.sleep(1)

  with patch_stdout(raw=True):
    task: asyncio.Task[None] = asyncio.create_task(follow())
    try:
      while True:
        try:
          command: str = clean(await session.prompt_async())
        except KeyboardInterrupt:
          continue
        if command in ("exit", "quit"):
          break
        if command:
          send(command)
    except EOFError:
      pass
    finally:
      task.cancel()
      if process and process.returncode is None:
        await close(process)


if __name__ == "__main__":
  if sys.argv[1:] in (["-h"], ["--help"]):
    print(__doc__.strip())
  elif sys.argv[1:]:
    sys.exit(asyncio.run(run_once(clean(" ".join(sys.argv[1:])))))
  else:
    load_config()
    asyncio.run(console())
