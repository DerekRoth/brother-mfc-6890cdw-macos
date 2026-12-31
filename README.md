# Brother MFC-6890CDW on current macOS

Unofficial replacement for Brother's discontinued driver, for printing and scanning over the network.
Universal (Apple silicon and Intel), macOS 12 or later. Tested on macOS 26 on Apple silicon only.

## Install

Download the `.pkg` from [Releases](../../releases/latest) and open it. It is not signed, so macOS blocks it the first time: go to
System Settings > Privacy & Security, click **Open Anyway**, then open it again. Installing over version 1
upgrades it in place.

**You do not need to add the printer or scanner.** After installation, "Brother MFC-6890CDW" is already in
System Settings > Printers & Scanners, and the scanner is in Image Capture. The entry macOS offers under
Add Printer is the bare device, which has no driver: ignore it. The device is found automatically on the local network.

To remove it, open `/Library/Printers/MFC6890/Uninstall.command`.

## How it works

`mfc6890d` is a background service that makes the device look like a driverless printer (IPP Everywhere)
and an AirScan scanner. macOS uses its built-in support for both, so there is no PPD or CUPS filter to
become obsolete. The service runs as `nobody`, listens on this Mac only (localhost:8289) and is not
announced on the network.

| Feature | Notes |
|---|---|
| Colour, black-and-white | black-and-white on plain paper at normal quality uses only black ink |
| Two-sided | plain paper, tray 1; other papers print one-sided |
| Quality | normal, high; photo papers print at up to 1200x2400 dpi |
| Paper | A3 to A6, Letter, Legal, Tabloid, B4, B5, photo sizes, envelopes; borderless where the printer allows it |
| Ink levels, errors | shown in the print queue |
| Scanning | glass and document feeder, colour and gray, one-sided |

## Troubleshooting

- Log: `log stream --predicate 'process == "mfc6890d"'`
- Printer on another subnet: `echo 192.168.1.20 | sudo tee /Library/Printers/MFC6890/host`, then
  `sudo launchctl kickstart -k system/local.mfc6890.driver`

## Build

    make pkg       # needs Xcode command line tools
    make test      # no printer needed

Signing and notarization (needs a paid Apple Developer account) are described in the `Makefile`.
`docs/PROTOCOL.md` describes the printer's protocol. `tests/compare.py` checks the output against Brother's
original filter; `src/ink.inc` is calibrated from measurements of that filter's output.

Not affiliated with or endorsed by Brother. Written with the help of Claude.

## License

MIT, see [LICENSE](LICENSE).
