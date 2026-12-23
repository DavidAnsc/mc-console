#!/usr/bin/env python3
"""Rebuild commands.json for another Minecraft version or for your own mods.

  python3 build_data.py server.jar [mod.jar ...]
"""
import glob
import json
import os
import re
import subprocess
import sys
import tempfile
import zipfile
from collections import defaultdict

if len(sys.argv) < 2:
  sys.exit(__doc__.strip())
jars = [os.path.abspath(p) for p in sys.argv[1:]]
work = tempfile.TemporaryDirectory()
subprocess.run(
  ["java", "-DbundlerMainClass=net.minecraft.data.Main", "-jar", jars[0], "--reports", "--output", "gen"],
  cwd=work.name, check=True, stdout=subprocess.DEVNULL,
)
with open(f"{work.name}/gen/reports/commands.json") as f:
  tree = json.load(f)
with open(f"{work.name}/gen/reports/registries.json") as f:
  regs = json.load(f)
jars[0] = glob.glob(f"{work.name}/versions/*/server-*.jar")[0]


def slim(n):
  o = {}
  if n['type'] == 'argument':
    o['p'] = n['parser'].replace('minecraft:', '').replace('brigadier:', '')
    if n.get('properties'): o['o'] = n['properties']
  if n.get('executable'): o['x'] = 1
  if n.get('redirect'): o['r'] = n['redirect'][0]
  if n.get('children'):
    o['c'] = {k: slim(v) for k, v in n['children'].items() if not k.startswith('minecraft:')}
  return o
root = slim(tree); root['c'].pop('publish', None)
strip = lambda s: s.removeprefix('minecraft:')
ids = {strip(k): sorted(strip(i) for i in v['entries']) for k, v in regs.items()}
found = defaultdict(set)
kinds = ['advancement', 'recipe', 'loot_table', 'enchantment', 'damage_type', 'dialog', 'worldgen/biome', 'worldgen/configured_feature', 'worldgen/structure', 'worldgen/template_pool', 'dimension', 'structure', 'function', 'predicate', 'item_modifier']
for jar in jars:
  for n in zipfile.ZipFile(jar).namelist():
    m = re.fullmatch(r'data/([^/]+)/(.+)\.(json|nbt|mcfunction)', n)
    if not m: continue
    ns, p = m[1], m[2]; pre = '' if ns == 'minecraft' else ns + ':'
    if p.startswith('datapacks/') : continue
    tag = p.startswith('tags/'); q = p[5:] if tag else p
    for k in kinds + (['block', 'item', 'entity_type', 'point_of_interest_type'] if tag else []):
      if q.startswith(k + '/'): found[('#' if tag else '') + k].add(('#' if tag else '') + pre + q[len(k) + 1:])
for k, v in found.items(): ids[k] = sorted(set(ids.get(k, [])) | v)
ids['dimension'] = ['overworld', 'the_nether', 'the_end']
keep = set(kinds) | {'attribute', 'block', 'item', 'entity_type', 'mob_effect', 'particle_type', 'point_of_interest_type', 'sound_event'}
ids = {k: v for k, v in ids.items() if k.lstrip('#') in keep}
out = os.path.join(os.path.dirname(os.path.realpath(__file__)), "commands.json")
with open(out, "w") as f:
  json.dump({"root": root, "ids": ids}, f, separators=(",", ":"))
print(f"Wrote {out}")
