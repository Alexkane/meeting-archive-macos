"""Pack the helper as an MCP Bundle (.mcpb), the file Claude's desktop app
installs with a double-click.

    python3 scripts/make-mcpb.py "build/Meeting Archive.app" "build/Meeting Archive.mcpb"

A .mcpb is a zip with manifest.json at its root (github.com/modelcontextprotocol/mcpb,
manifest version 0.3). The tool list in the manifest is not typed here: it is
asked of the helper itself, so the bundle can't describe tools the helper
doesn't have.

NOT YET INSTALLED INTO A REAL CLAUDE. The format follows the published spec,
but nobody has double-clicked one of these and watched Claude accept it.
"""
import json, os, plistlib, subprocess, sys, tempfile, zipfile

app, out = sys.argv[1], sys.argv[2]
helper = os.path.join(app, "Contents/Helpers/meeting-archive-mcp")
version = plistlib.load(open(os.path.join(app, "Contents/Info.plist"), "rb"))["CFBundleShortVersionString"]

# Ask the helper what it offers, in a throwaway home so nothing real is touched.
with tempfile.TemporaryDirectory() as home:
    requests = "\n".join(json.dumps(r) for r in [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"clientInfo": {"name": "make-mcpb"}}},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    ]) + "\n"
    replies = subprocess.run([helper, "--refresh", "granola"], input=requests, capture_output=True, text=True,
                             env={**os.environ, "MEETING_ARCHIVE_HOME": home}, check=True).stdout.splitlines()
tools = json.loads(replies[1])["result"]["tools"]

manifest = {
    "manifest_version": "0.3",
    "name": "meeting-archive",
    "display_name": "Meeting Archive",
    "version": version,
    "description": "Search and read your meeting notes and transcripts, kept in a file on this Mac.",
    "long_description": "Meetings from every note-taker you have used, in one archive on your Mac. "
                        "Claude can search them, list them by date or person, and read one with its transcript. "
                        "It can never change or delete a meeting.",
    "author": {"name": "Kane Tech Group"},
    "server": {
        "type": "binary",
        "entry_point": "server/meeting-archive-mcp",
        "mcp_config": {"command": "${__dirname}/server/meeting-archive-mcp", "args": ["--refresh", "granola"], "env": {}},
    },
    "tools": [{"name": t["name"], "description": t["description"].split(". ")[0].rstrip(".") + "."} for t in tools],
    "compatibility": {"platforms": ["darwin"]},
    "icon": "icon.png",
}

icon = os.path.join(os.path.dirname(app), "AppIcon.iconset/icon_256x256.png")
if os.path.exists(out):
    os.remove(out)
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as bundle:
    bundle.writestr("manifest.json", json.dumps(manifest, indent=2) + "\n")
    info = zipfile.ZipInfo.from_file(helper, "server/meeting-archive-mcp")
    info.external_attr = 0o755 << 16          # zip must carry the executable bit, or Claude can't run it
    info.compress_type = zipfile.ZIP_DEFLATED
    bundle.writestr(info, open(helper, "rb").read())
    if os.path.exists(icon):
        bundle.write(icon, "icon.png")
print(f"wrote {out} ({os.path.getsize(out) // 1024} KB, {len(tools)} tools, version {version})")
