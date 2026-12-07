# Troubleshooting

**Is my own save safe?** Yes. The received save goes into a free slot. Next time the same slot is updated, after a copy is kept in `coop_backups`. Saves live in `%LOCALAPPDATA%\Voyage\Saved\SaveGames`.

**"Game already open: save not updated".** The save is sent only while the friend's game is closed.

**"Different mod versions".** Press Update in the launcher on both PCs, or install the same zip.

**"Different game versions".** Both PCs need the same version of the game: update the older one.

**My friend is not in the launcher list.** Both launchers must be open on the same network (Wi-Fi, Hamachi or Radmin). Allow the launcher when Windows asks about private networks. On Tailscale, use the invite code. With a tunnel such as ngrok (`ngrok tcp 27015` on the host), the friend types the address it shows, for example `0.tcp.ngrok.io:12345`, in "Join by address or code".

**My friend has my backpack.** The save is a copy of the host's, so the friend starts with the same character.

**It never connects.** Same password? One Host and one Join? Allow PowerShell on TCP port 27015 in the host's firewall. Outside your home network, use a VPN.

**"Already running" / "port in use".** Close the other launcher or Play Coop window.

**I am online but I don't see my friend.** Wait 15 seconds after loading. `ue4ss/UE4SS.log` must contain `[Coop] ready`; if not, UE4SS is not installed correctly.

**Things are different on the two PCs.** You are not on the same save, or somebody started a new game.

**Did you use the old version?** Delete `ue4ss/Mods/MultiplayerSync`.

**Reporting a bug.** Use the [bug form](../../../issues/new?template=bug_report.yml): say what you were doing, add a screenshot or a video, and attach `Voyage/Binaries/Win64/ue4ss/UE4SS.log` from both PCs. Copy it *before* restarting the game. Reports are public: do not upload the `coop_*` files, they can contain your IP address.

**Good to know**
- Loot from egg sacks and monsters is personal: each player gets their own.
- The password protects the connection, but the traffic is not encrypted. Play with people you trust.
- Uninstall: delete `ue4ss/Mods/LastCaretakerCoop`, `Launcher`, `NotTheLastCaretaker.version`, `Play Coop.bat`, `CoopBridge.ps1` and the `coop_*` files (keep `coop_backups` if you want the old saves).
