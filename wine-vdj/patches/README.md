# Patches

Seven local patches plus one carried from wine-staging. All apply cleanly with
`patch -p1` against the pinned `wine-src` (currently Wine 11.21).

- `winealsa-midi-deviceinterface.patch` — `dlls/winealsa.drv/alsamidi.c`.
  Derives USB vid/pid/interface-number from the ALSA sequencer client and
  answers `DRV_QUERYDEVICEINTERFACE[SIZE]`, so a MIDI port can be identified
  by VID/PID at all. Not filed upstream yet.

- `winmm-midiinmessage-deviceid.patch` — `dlls/winmm/winmm.c`. Five-line fix
  so `midiInMessage()` falls back to treating its handle as a device id, the
  same way `midiOutMessage()` already does — without it, MIDI input never
  gets an interface path even after the patch above. Not filed upstream yet.

- `mmdevapi-deviceinterface-path.patch` — `dlls/mmdevapi/devenum.c`. Stores
  the device path `winepulse.drv` already computes (carrying real USB
  vid/pid) under `deviceinterface_key`, instead of a bare endpoint GUID.
  General-purpose — fixes every USB/HDAUDIO audio endpoint for any
  application, not just this controller. Not filed upstream yet.

- `shell32-drive-canrename.patch` — `dlls/shell32/shlfolder.c`. One line:
  adds `SFGAO_CANRENAME` to the attribute mask `SHELL32_GetItemAttributes()`
  allows for drive items. Windows reports it for drives (renaming a drive
  relabels the volume) and ReactOS' `CDrivesFolder` does too; Wine omits it,
  so `IShellFolder::GetAttributesOf(SFGAO_CANRENAME)` returns 0 for every
  drive. VirtualDJ uses exactly that attribute to tell real drives apart
  from shell namespace extensions when it fills `Local Music → Drives`, so
  under stock Wine it discards every drive and the folder renders empty.
  General-purpose, not VirtualDJ-specific. Harmless side effect: drives now
  advertise themselves as renameable, but `ISF_MyComputer_fnSetNameOf()` is
  a stub returning `E_FAIL`, so an actual rename just fails. Not filed
  upstream yet.

- `0003-wined3d-fix-vk-swapchain-rendering-too-dark-by-suppo.patch` —
  `dlls/wined3d/swapchain.c`, `dlls/wined3d/view.c`. Carried unmodified from
  wine-staging's `wined3d_unorm_srgb` series: supports render target views
  for swapchains with more than one back buffer, without which Vulkan
  swapchain output renders too dark and VirtualDJ's skin shows UI glitches.
  This build is `.full` rather than `.staging`, so the patch is carried here
  instead of coming in with the Staging set.

- `winex11-pinch-to-wheel.patch` — `dlls/winex11.drv/mouse.c`,
  `dlls/winex11.drv/x11drv.h`. Negotiates XInput 2.4 instead of 2.2, selects
  touchpad pinch gesture events next to the touch events Wine already
  selects on its windows, and turns each 15% of pinch scale into one
  `WM_MOUSEWHEEL` notch at the cursor: spreading the fingers is wheel up,
  pinching wheel down. Stock Wine never asks the X server for pinch events,
  so the BPM editor, which zooms only on the wheel and ignores keyboard
  mappings, cannot be zoomed without a mouse wheel or two-finger scroll.
  Deliberately not Windows-faithful: Windows delivers pinch to legacy apps
  as Ctrl+wheel, but plain wheel is what zooms in VirtualDJ. Needs an X server
  with XI 2.4 gestures (verified with XWayland 24.1 under mutter, which
  forwards `zwp_pointer_gestures_v1` pinches to X11 windows); an older
  server negotiates a lower version and nothing changes. Not upstreamable as is.

- `ntdll-execution-state-idle-inhibit.patch` — `dlls/ntdll/unix/system.c`,
  `dlls/ntdll/Makefile.in`. Turns `NtSetThreadExecutionState` from a stub
  into a logind "idle" inhibitor lock: `ES_CONTINUOUS | ES_DISPLAY_REQUIRED`
  takes it, `ES_CONTINUOUS` alone releases it. VirtualDJ makes exactly that
  pair, once at startup and once at exit (traced with `+relay`), and the
  DDJ-FLX10 talks MIDI/HID rather than through libinput, so without this a
  set played from the controller alone lets the screen dim, blank and lock.
  logind returns the lock as a file descriptor, so a crash or kill releases
  it too. libdbus is `dlopen`ed the way `mountmgr.sys` does it, on a private
  connection closed right after the call. Honoured by KDE's PowerDevil
  (no dimming, blanking, auto-lock or idle suspend while held); GNOME does
  not watch logind idle inhibitors as far as known (untested). Deliberate
  simplifications: one state per process rather than per thread,
  `ES_SYSTEM_REQUIRED` alone takes no lock (logind's nearest match would
  also refuse user-initiated suspend), and one-shot calls without
  `ES_CONTINUOUS` are not forwarded. Not filed upstream yet.

- `kernelbase-isenclavetypesupported.patch` — `dlls/kernelbase/memory.c`,
  `dlls/kernelbase/kernelbase.spec`, `dlls/kernel32/kernel32.spec`,
  `include/winbase.h`. Exports `IsEnclaveTypeSupported` from kernelbase (and
  kernel32, forwarding to it), always answering FALSE with
  `ERROR_NOT_SUPPORTED`, which is what Windows says on a machine without VBS
  and the true answer under Wine. Wine lists the function only as a
  commented-out stub, so it is missing from the exports entirely, and the
  loader binds the import to a thunk that raises `EXCEPTION_WINE_STUB`
  (0x80000100) when called. VirtualDJ 8.5.9729 calls
  `IsEnclaveTypeSupported(ENCLAVE_TYPE_VBS)` on every start, to fill a
  `vbs=yes|no` tag in the settings summary it builds next to `eqMode=`,
  `stemsMode=` and `stemsFix=`, so without this it crashes within seconds of
  launch, and its crash guard relaunches it in a loop. Still a stub in Wine
  11.21. Not filed upstream yet.

## Built per module

These are not in the `patches` list. Each set is built into its one module
(`winewayland.so`, `winex11.so`, `dxgi.dll`, `d3d11.dll`, `win32u.so`,
`wineserver`, `ws2_32.dll`), which is then swapped into the full build, so
changing one does not rebuild all of Wine.

The `virtualdj` command runs on the Wayland driver, and these patches are
what make it usable for VirtualDJ on KDE Plasma. What was
tested, what is still open and what Wayland rules out is in
`WAYLAND-GAPS.md`. None is filed upstream.

- `winewayland-smooth-scroll.patch` — `wayland_pointer.c`. Turns touchpad
  scroll distance (`wl_pointer.axis` with no notch attached) into wheel
  messages, in whole notches with the remainder carried over, as XWayland
  does. Stock Wine ignores it, so two-finger scroll does nothing.

- `winewayland-app-move.patch` — `window.c`, `wayland_pointer.c`,
  `waylanddrv.h`. When an application moves its own window with
  `SetWindowPos` while a button is down (a skin title bar), hands the move to
  the compositor with `xdg_toplevel_move`. Without it the surface stays put
  while the Win32 position changes, the pointer appears to move by the same
  amount, and the window runs away until clicks no longer reach it.

- `winewayland-fractional-size.patch` — `wayland_surface.c`, `window.c`.
  Maps the window size to surface coordinates from the origin, so that at a
  fractional scale it no longer depends on the window position and comes out
  a pixel off the client surface (a white line along one edge).

- `winewayland-placed-popups.patch` — `window.c`. Makes a bare, unowned
  popup (menu, dropdown) a subsurface of the window under it, so it appears
  where the application put it, not where the compositor places new windows.

- `winewayland-pinch-to-wheel.patch` — `wayland.c`, `wayland_pointer.c`,
  `waylanddrv.h`, `Makefile.in`, vendored
  `pointer-gestures-unstable-v1.xml`. The Wayland twin of
  `winex11-pinch-to-wheel.patch`: binds `zwp_pointer_gestures_v1` and turns
  pinch scale into `WM_MOUSEWHEEL` notches.

- `winewayland-swap-frame-timeout.patch` — `opengl.c`. A buffer swap waits
  at most 100 ms for the compositor's frame callback, and once the
  compositor has stopped sending them (hidden or unmapped surface) does not
  wait at all until they return. Stock Wine waits without limit, and since
  one wined3d thread draws every window of the process, one hidden window
  that keeps drawing stops all of them.

- `winewayland-frame-wait-deadline.patch` — `opengl.c`. Two corrections to
  the wait above. The 100 ms are counted over the whole wait: one call into
  libwayland comes back whenever anything arrives from the compositor, for
  any thread, and the wait began anew each time, 961 ms in one trace. And a
  window the application has hidden does not wait even once. Before this,
  closing the Visuals picker stopped the skin for about a second.

- `winewayland-subsurface-pointer.patch` — `wayland_surface.c`, `window.c`,
  `wayland_pointer.c`, `waylanddrv.h`. Sends a subsurface's new position as
  soon as the window moves, not with its next drawn frame, and maps pointer
  positions with the position the compositor has confirmed. Without it,
  owned windows (VirtualDJ's editors) do not follow a drag and clicks land
  in the wrong place.

- `winewayland-subsurface-stacking.patch` — `window.c`, `wayland_surface.c`,
  `wayland_pointer.c`, `waylanddrv.h`. Stacks the subsurfaces of one owner
  in Win32 z-order: when a window is shown or its z-order changes, its
  surface is placed right above the next window down that shares its owner,
  and a plain move leaves the order alone. A button press on a subsurface
  raises its window, which the compositor only does for toplevels. Stock
  Wine places every subsurface "above the owner", which is below all the
  others, so a menu opened from an owned window appears underneath it.

- `winewayland-grab-pointer.patch` — `wayland_pointer.c`. Stops clamping the
  pointer position to the window while a button is held. Stock Wine always
  clamps, so in a drag that leaves the window (resizing an editor by its
  edge) the application sees the pointer one pixel inside the edge and the
  window grows a pixel or two per motion event, however far the pointer
  went.

- `winewayland-work-area-maximize.patch` — `wayland.c`, `wayland_surface.c`,
  `display.c`, `window.c`, `waylanddrv.h`. Binds `xdg_wm_base` version 4
  and reports the size from `xdg_toplevel.configure_bounds` as the
  monitor's work area, where stock Wine reports the whole monitor. A window
  sized to exactly the work area is then maximized with
  `xdg_toplevel_set_maximized`, with the lifted size limits committed
  first: KWin will neither maximize nor restore a window it still takes for
  fixed-size. VirtualDJ
  has no `WS_MAXIMIZE`: its maximized state is a window on the work area,
  which stock Wine cannot tell from full screen. Wayland does not say where
  a panel is, so the work area is taken from the monitor's top left.
  The maximized state is remembered rather than re-derived when the
  compositor resizes the window, and a window with no maximize box that the
  compositor maximizes gets that state instead of `WS_MAXIMIZE`.

- `winewayland-monitor-position.patch` — `display.c`. Puts each monitor's
  position into its mode list. With one mode per output, as KWin reports,
  win32u takes the position from that list, where stock Wine leaves it at
  0,0: a second screen then lies on top of the first, and its usable area
  comes out as the strip the two do not share.

- `winewayland-follow-output.patch` — `wayland_surface.c`, `window.c`,
  `display.c`, `waylanddrv.h`. Listens to `wl_surface.enter/leave` and
  moves a toplevel's Win32 position to the monitor of the output it is
  really on, so an application asking which monitor its window is on gets
  the true answer. Full screen is requested on the output the window
  covers (`xdg_toplevel_set_fullscreen` with an output, where stock Wine
  passes none), and whether a window is full screen is taken from the
  compositor, not from a position that is not real.

- `winewayland-popup-toplevel.patch` — `window.c`. Attaches a popup to the
  toplevel it opens over when that is not its owner: the one the pointer is
  in, or else the one that holds its top left corner. VirtualDJ's menus are
  all owned by the main window, so a menu opened from the Visuals window on
  another screen was placed from the main window's surface, at its scale,
  and underneath the Visuals window.

- `winewayland-scale-lock-order.patch` — `wayland_surface.c`. The scale
  handler lets go of the window data before it has win32u update the client
  surfaces. Stock Wine holds it, while a thread that updates client
  surfaces from win32u takes the two locks the other way round; a window
  appearing on a screen of another scale froze the program.

- `winewayland-fullscreen-retarget.patch` — `window.c`, `waylanddrv.h`.
  Asks for full screen again when a window that is full screen is moved to
  another monitor, leaving full screen first: KWin keeps a full-screen
  window on its output otherwise. Also holds back the move of a window's
  Win32 position to its output while full screen is asked for and not yet
  granted.

- `winewayland-monitor-edid.patch` — `display.c`. Hands win32u each
  monitor's EDID, read from `/sys/class/drm/card*-<output name>/edid`: the
  compositor names an output after its kernel connector, and Wayland has no
  EDID of its own to give. Without one every monitor is the same
  `Default_Monitor`. A built-in panel (`eDP-`, `LVDS-`, `DSI-`) names itself
  by its part number, so its display name is rewritten to "Laptop Screen".

- `winewayland-touch.patch` — new `wayland_touch.c`, `wayland.c`,
  `waylanddrv.h`, `Makefile.in`. `wl_touch` input sent on as
  `WM_POINTERDOWN/UPDATE/UP`, as winex11 does. **Not in the build:** it
  compiles but has never been run, for lack of a touchscreen.

- `dxgi-output-waitforvblank.patch` — `dlls/dxgi/output.c`. Implements
  `IDXGIOutput::WaitForVBlank`, a stub returning `E_NOTIMPL` in Wine 11.21,
  by sleeping until the next multiple of the refresh period. VirtualDJ's
  frame limiter is built on it: it waits refresh rate / `skinFPS` vertical
  blanks before each frame and ignores the return value. With the stub the
  limiter did nothing, the skin ran at about 115 fps, and with the Visuals
  window and Visualization Settings open the GUI stalled for 100 ms at a
  time. Applies under X11 and Wayland alike. The vertical blank is
  approximated from the clock, not taken from the display.

- `winex11-foreign-window-offscreen.patch` — `dlls/winex11.drv/init.c`.
  A GL or Vulkan surface on a window that another process owns is always
  drawn offscreen and copied into that window's X window. Chromium (and so
  every Electron app, DJ.Studio included) draws from its GPU process into
  the browser process's window. The X11 driver attaches a client window
  only to an X window of its own process; for anyone else's window the
  attach does nothing, and the drawing lands in a window nobody shows.
  Stock Wine still picks that path when it thinks no clipping is needed,
  and its check compares the visible region, in screen coordinates, with
  the client rect from (0,0): they match only when the client area starts
  at the screen's top-left corner. DJ.Studio's maximized main window gets
  there after being minimized and restored, which KDE Plasma does by
  itself when the screen turns off (it marks X11 windows hidden and Wine
  minimizes them). From then on the main screen stayed black. Affects the
  X11 driver only, so DJ.Studio, not the `virtualdj` command. Not filed
  upstream yet.

- `ws2_32-nla-network-list.patch` — `dlls/ws2_32/protocol.c`. Answers
  `WSALookupServiceBegin/Next/End` for the Network Location Awareness
  namespace (`NS_NLA`), the list of networks the machine is on. Wine 11.21
  stubs all three, and Chromium (so every Electron app) reads a failed
  `WSALookupServiceBegin` as "online", so `navigator.onLine` and Electron's
  `net.isOnline()` were always true. DJ.Studio loads its interface from its
  servers when online and from a cached copy when offline. With the network
  off, it took the online path, failed, and left a window with no interface:
  three loading dots, and menu actions like File > New did nothing. The
  patch reports one network, named "Network", while a default route
  (IPv4 or IPv6) goes out through an interface that is up and not loopback,
  and none otherwise. So Docker bridges, which are up but carry no default
  route, do not count. Wine's address-change notification, which Chromium
  re-checks on, already works. Names, GUIDs, other namespaces and the
  queries `WSALookupServiceBegin` is given are not looked at; other lookups
  stay stubs. Not filed upstream yet.

- `win32u-monitor-device-string.patch` — `dlls/win32u/sysparams.c`.
  `EnumDisplayDevices` gives a monitor's EDID display name as its
  `DeviceString` where it has one. Wine 11.21 gives "Generic Non-PnP
  Monitor" for every monitor, and VirtualDJ shows that string to tell the
  screens apart. Applies under X11 and Wayland alike; on Wayland it needs
  `winewayland-monitor-edid.patch` to have a name to give.

- `d3d11-texture2d-initial-data-fault.patch` — `dlls/d3d11/texture.c`.
  Catches a page fault while `CreateTexture2D` copies its initial data, lets
  go of the wined3d lock and returns `E_INVALIDARG`. VirtualDJ sometimes
  hands over less memory than the texture needs and catches the fault
  itself; on Windows nothing is locked there, in Wine the global wined3d
  lock stayed held and every thread using Direct3D stopped, the render
  thread and then the whole program. Seen once a second window (Visuals on
  the TV) is open and the frame limiter works. The half-made texture is
  leaked. Other calls that copy application memory under that lock are not
  guarded.

- `dxgi-shared-handle.patch` — `dlls/dxgi/resource.c` — and
  `d3d11-shared-texture.patch` — `dlls/d3d11/texture.c`, `device.c`,
  `view.c`, `d3d11_private.h`. `IDXGIResource::GetSharedHandle` and
  `ID3D11Device::OpenSharedResource`, both stubs in Wine 11.21, for two
  devices of one process. VirtualDJ draws video on a device of its own and
  shares a texture with the skin's device to show it in the MASTER VIDEO
  box, which stayed empty. Wine cannot share a texture between devices, so
  the opening device gets a texture of its own, and the content is copied
  across each time the application takes the shared texture off as render
  target. The copy goes through system memory, is a frame or more late, and
  is skipped while the drawing thread has not yet reached the previous one
  (an event query tells): reading back any sooner waits for that thread
  with the global wined3d lock held, which stalled the skin for 20 to 50 ms
  at a time. The handle is the address of a wined3d object, no kernel
  handle, and means nothing to another process. One mip level, one layer,
  no multisampling; keyed mutexes and NT handles are not covered. Applies
  under X11 and Wayland alike.

- `d3d11-nv12-planes.patch` — `dlls/d3d11/texture.c`, `view.c`,
  `d3d11_private.h`. An NV12 texture that is only read by shaders, which
  wined3d's OpenGL renderer refuses to make (it has no planar formats; the
  Vulkan renderer has), is made of two textures, R8 for luma and R8G8 for
  chroma, and a shader resource view gets the one its format names.
  VirtualDJ's Visuals picker makes its thumbnails this way; with the
  refusal they showed as noise, and the fault guarded against above came
  from the same place. Mapping, updating or copying such a texture reaches
  its luma plane only, and one with any bind flag but shader resource is
  still refused. Applies under X11 and Wayland alike.

- `dxgi-swapchain-device-factory-output.patch` — `dlls/dxgi/device.c`.
  A D3D11 swapchain keeps the wined3d output of the window's monitor, and
  Wine 11.21 looked it up through the factory the swapchain is made
  through, while the swapchain holds a reference only to the factory of its
  device's adapter. VirtualDJ makes its swapchains through a factory of its
  own and releases it straight away, which frees that factory's outputs;
  each swapchain then read the freed output for the gamma ramp when it was
  released, which showed as `CreateDCW no driver found for L"…"` with heap
  garbage for a name. The output is now looked up through the device's
  factory. Upstream has the same code; not filed yet. Covered by the
  `dxgi-vdj` check below: without the patch, its heap checking turns the
  stale read into a crash in `CreateDCW` when the first swapchain is
  released.

- `server-completion-dead-waiter.patch` — `server/completion.c`. When a
  completion port's message wakes a thread whose process has already died,
  wineserver kills that thread on the spot, which frees the wait object
  `add_completion` and `wake_up` are still using. It happens when a process
  in a job and the thread waiting on the job's port die together, as
  `winedevice.exe` and `services.exe` do when a prefix is killed. The wait
  is now held across the wake-up and the list walked afresh once it has
  changed. Stock Wine 11.21 has the same code; not filed yet. Covered by
  the `wineserver-job-kill` check below.

## Tests

These patches add tests and nothing else. They are built into the test
executables (`dxgi-tests` in `flake.nix`), never into a DLL, so a test can be
changed without rebuilding any part of Wine. `mkWineTest` runs one test file
against the `wine-vdj` build in the Nix build sandbox: a new prefix, Mesa's
software OpenGL, and Xvfb for the X11 driver or, for the Wayland driver, a
headless weston or KWin's virtual outputs, so no GPU, screen or sound device
is touched. Only KWin has more than one screen or a fractional scale; its
outputs' scales and positions are set with `kscreen-doctor` and checked
before the result counts. Both heaps
are checked: `WINEDEBUG=warn+heap` fills the Windows side's freed memory
with `0xfeeefeee`, and glibc's `libc_malloc_debug.so` checks the Linux
side's, where the drivers allocate, and aborts when it finds it damaged. A
check fails on a failed or skipped test, on a test that ran nothing, on a
crash, on a test still running at its timeout, and on any `err:` line not
allowed for it, since a read of freed memory often shows only there. On
Wayland, the driver's start-up `err:` lines about optional protocols the
compositor lacks are allowed.

- `dxgi-tests-vdj.patch` — new `dlls/dxgi/tests/vdj.c`, `vdj_stress.c`,
  `Makefile.in`.
  - `vdj.c`: the dxgi calls VirtualDJ makes, made the way it makes them,
    where `dxgi.c` does not cover them: swapchains made through a factory
    that is released straight away, a window's new swapchain made before
    the old one goes. Run as the `dxgi` check:
    `nix build path:/etc/nixos#checks.x86_64-linux.wine-vdj-dxgi`.
  - `vdj_stress.c`: a load like VirtualDJ's, for `VDJ_STRESS_SECONDS`. Two
    D3D11 devices, the skin's and the video's, each drawn and presented
    from a thread of its own; the video device draws into a texture the
    skin's device opens (MASTER VIDEO); the skin is paced by
    `WaitForVBlank`. Meanwhile the main thread opens, hides and closes a
    popup (the Visuals picker), gives a child window a new swapchain,
    replaces the Visuals window while the video thread draws it, and
    hides it now and then, each new swapchain made before the old one
    goes. The skin covers the primary monitor's work area, which is how
    VirtualDJ maximizes, and the process is per-monitor DPI aware, as
    VirtualDJ's manifest says. With a second monitor, the Visuals window
    is full screen on it and every other picker opens over it, and the
    test checks that the Visuals window stays on that monitor. It looks
    for crashes, heap damage and hangs (the video thread stopping for 5 s)
    rather than for results. Run on Wayland, as VirtualDJ is, and on X11
    as a control: `-stress-wayland` on weston, one screen;
    `-stress-kwin` on KWin with the screens of a gig, the panel at scale
    1.45 and the TV to its right at scale 2 (at the panel's 2880x1800,
    since KWin's virtual outputs are all one size); `-stress-x11`. As in
    `nix build path:/etc/nixos#checks.x86_64-linux.wine-vdj-stress-kwin`.

`wineserver-job-kill` needs no test executable. With wineserver stopped, it
kills `winedevice.exe` and then `services.exe`, which waits on their job's
completion port, and checks that wineserver survives handling the two deaths
in that order.

`nix run path:/etc/nixos#wine-vdj-stress -- [seconds]` runs `vdj_stress.c` on
the real desktop, GPUs and screens, in a prefix of its own. It takes over the
screens. A guard records memory to a `.memory.csv` next to the log and stops
the test when less than `VDJ_STRESS_MIN_AVAILABLE_MB` (8192) is available: an
unguarded run filled all 30 GB in ten minutes, and the kernel killed KWin.
That run's screen had locked and turned off: KWin holds a closed window's
buffers until its close animation ends, which needs rendering, so the test's
windows piled up (5.7 GB in a minute on a nested KWin with its outputs off,
0.4 GB with them on, 1.7 GB with them off and close animations disabled). The
command therefore holds a `kde-inhibit` for as long as it runs. It
does not use `libc_malloc_debug.so`: with that loaded, NVIDIA's EGL aborts in
a `realloc` during its own start-up (`realloc(): invalid old size`), in 27
of 42 starts with it and in none of 45 without it. It uses glibc's tunables
instead (no per-thread cache, no fast bins, freed memory poisoned).

Delete a patch from `flake.nix`'s `patches` list once its fix lands in
upstream Wine and the pinned `wine-src` moves past it.
