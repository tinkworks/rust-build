- Desktop app on Linux: zbus 5.19.3 and zvariant 5.15.2 fix RUSTSEC-2026-0724, RUSTSEC-2026-0740,
  RUSTSEC-2026-0741 and RUSTSEC-2026-0752, where one message could cut the app off from D-Bus, which
  it uses for accessibility, or make it use up memory or panic, and a deadlock could stop a D-Bus
  service from answering calls.
