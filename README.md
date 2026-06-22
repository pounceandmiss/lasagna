# Lasagna

PoC lazarus frontend to [tacky](https://github.com/pounceandmiss/tacky).
The XMPP side runs out of process in tacky's
`tackyd-json` daemon; Lasagna just talks to it over a pipe and draws the chat.

![Lasagna](docs/screenshot.png)

## Getting the daemon

Lasagna doesn't bundle `tackyd-json` — you need to drop your own. Build it from the
tacky repo (`make tackyd-json`) and drop the binary next to the `lasagna`
executable:

```
lasagna
tackyd-json      # <- here (tackyd-json.exe on Windows)
```

## Building

Needs FPC + Lazarus with the qt5 widgetset (the `libQt5Pas` binding):

```
lazbuild --ws=qt5 lasagna.lpi
```

There's also a small headless test for the daemon transport:

```
fpc -Mobjfpc -Fusrc -FUtest/units -otest/bridgetest test/bridgetest.lpr
```
