# mc

A fast terminal console for your Minecraft server, with autocomplete. It works over SSH, so it's a good fit for a server running on a Raspberry Pi at home.

```
❯ /gamerule keep_inventory t
                           true
 ● 2 online  <value: true/false>
```

- **Autocomplete as you type** for every command, item, mob, effect, online player and `@a` selector
- **Loose matching:** `keepinv` finds `keep_inventory`
- **Hints** that show what comes next and point out mistakes before you press Enter
- **Live server log** above the prompt, with chat, joins and command results
- **Reconnects by itself** if the network drops
- **No RCON:** no extra password or open port, just your SSH key

## What you need

- **Your computer:** macOS or Linux, with Python 3.12 or newer
- **Your server:** Linux, with Minecraft running as a systemd service named `minecraft`
- **Between them:** SSH login with a key

The included autocomplete data is for Minecraft 1.21.11. [Using another version?](#other-versions-and-mods)

## Set up the server

You do this once. It gives the Minecraft service a private pipe that `mc` can type commands into.

1. Copy the two files to your server:

   ```bash
   scp server/minecraft.socket server/console.conf pi@raspberrypi.local:
   ```

2. On the server, open `minecraft.socket` and set `SocketUser` to the user you log in as.

3. Still on the server, put the files in place and restart Minecraft. This disconnects anyone who is playing.

   ```bash
   sudo mkdir -p /etc/systemd/system/minecraft.service.d
   sudo cp minecraft.socket /etc/systemd/system/
   sudo cp console.conf /etc/systemd/system/minecraft.service.d/
   sudo systemctl daemon-reload
   sudo systemctl restart minecraft
   ```

## Set up your computer

1. Download `mc` and the one library it uses:

   ```bash
   git clone https://github.com/DavidAnsc/mc-console.git
   cd mc-console
   python3 -m pip install prompt_toolkit
   ```

2. Add it to your path. `~/.local/bin` needs to be in your `PATH`.

   ```bash
   mkdir -p ~/.local/bin
   ln -s "$PWD/mc" ~/.local/bin/mc
   ```

3. Create `~/.config/mc/config.json`:

   ```json
   {
     "host": "pi@raspberrypi.local",
     "key": "~/.ssh/id_ed25519",
     "server_dir": "~/minecraft-server"
   }
   ```

   Only `host` is required. Leave out `key` to use your normal SSH settings. `server_dir` is the Minecraft folder on the server, and `~/minecraft-server` is the default.

## Use it

Open the console:

```bash
mc
```

Or run one command and exit:

```bash
mc gamerule keep_inventory true
```

Put quotes around commands that use brackets: `mc 'kill @e[type=zombie]'`.

| Key | What it does |
| --- | --- |
| Tab | Accept the top suggestion and move on |
| ↑ ↓ | Move through suggestions, or past commands when none are showing |
| → | Accept the grey suggestion from your history |
| Enter | Run the command |
| Ctrl-D | Leave the console |

The `/` in front of a command is optional.

> [!WARNING]
> `/stop` shuts down the server for everyone, and `mc` can't start it again. To leave the console, use Ctrl-D or type `exit`.

## Other versions and mods

Rebuild the autocomplete data from your own `server.jar`. You need the Java version that your server uses.

```bash
python3 build_data.py server.jar
```

To include functions, tags and other data from mods or zipped data packs, add their files:

```bash
python3 build_data.py server.jar some-mod.jar some-datapack.zip
```

Commands your server doesn't share with vanilla Minecraft still run, but they won't autocomplete.

## If something goes wrong

| Message | What to do |
| --- | --- |
| `The Minecraft server is stopped.` | Start it with `sudo systemctl start minecraft` on the server |
| `The Minecraft server needs one restart…` | Finish [setting up the server](#set-up-the-server), including the restart |
| `Can't reach the server…` | Check that `ssh` to the same host works without asking for a password |
| `externally-managed-environment` from pip | Add `--break-system-packages` to the `pip install` command, or use a virtual environment |
