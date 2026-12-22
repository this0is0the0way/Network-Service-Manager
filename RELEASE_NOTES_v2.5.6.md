# Network Service Manager v2.5.6

## Changes

- The profile wizard and Network profile editor now accept either an IPv4
  address or a host name for `PingTarget`.
- Profile preflight rejects exact duplicate IPv4 address/mask entries and exact
  duplicate routes before any network command is run.
- Offline regression tests now match the current ASIX/Realtek VLAN removal
  behaviour and use mocks compatible with the current implementation.

## Preserved behaviour

- IPv4, VLAN, DHCP, route application and original-state restore behaviour are
  unchanged.
- The release does not run or modify the computer's real network configuration.

## Validation

- `tests\AdapterDetection.Tests.ps1` passed in Windows PowerShell 5.1.
- `NetworkManager.ps1` passed PowerShell syntax parsing.
