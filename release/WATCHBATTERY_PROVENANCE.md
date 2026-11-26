# Provenance of `watchbattery`

Source: `scripts/helpers/watchbattery.c`, added 2026-11-25 to replace upstream AirBattery's prebuilt `comptest`
binary (whose credited source, a public gist by nikias, states no license). Neither the gist nor `comptest` is part
of this release. This is a factual record, not a legal opinion.

## What it was written from
- `include/libimobiledevice/companion_proxy.h` and `src/companion_proxy.c` of libimobiledevice 73b6fd1
  (LGPL-2.1-or-later, Copyright (c) 2019-2020 Nikias Bassen): the API used, one connection per query, and the shape
  of a registry reply.
- AirBattery's own parser (`IDeviceBattery.swift`, AGPL-3.0): the output lines it looks for, including the
  `Checking watch <id>` marker and the keys `DeviceName`, `ProductType`, `BatteryCurrentCapacity`,
  `BatteryIsCharging`. These interface strings match what `comptest` printed, because the parser was written for it.

## Exposure
About the first 40 lines of the unlicensed gist had been displayed to the author (an AI coding agent) earlier the
same day while checking whether it carried a license. The new helper is therefore **not** a formal clean-room
implementation.

## Similarity measurement (comments removed, C tokens)
| Compared with | Tokens of `watchbattery.c` (934) inside identical runs of 8+ | Longest identical run |
|---|---|---|
| the unlicensed gist | 108 (11.6%) | 20 (`#include` lines) |
| libimobiledevice `tools/ideviceinfo.c` (LGPL) | 78 (8.4%) | 15 |
| libimobiledevice `tools/idevicename.c` (LGPL) | 66 (7.1%) | 20 |
| libimobiledevice `src/companion_proxy.c` (LGPL) | 33 (3.5%) | 13 |

All nine runs shared with the gist are `#include` lines, a function-signature fragment ending in
`const char *key) { companion_proxy_client_t`, the start of `main`, `SIGPIPE` signal setup, and the
`idevice_new_with_options(..., IDEVICE_LOOKUP_USBMUX | IDEVICE_LOOKUP_NETWORK)` call. Of 61 eight-token windows shared
with the gist, 48 also occur in libimobiledevice's licensed code; the other 13 belong to the `companion_proxy.h`
include line, that signature fragment, the signal setup and the connect call. Shared string literals are the three
battery/product key names, `"true"` and `"false"`. No copied block of program logic was found: the query helpers,
type and range checks, all-or-nothing output per watch and the run-time limit have no counterpart in the measured runs.
