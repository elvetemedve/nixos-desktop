{ pkgs, ... }:

# OpenSnitch application firewall, for restricting what individual programs
# (e.g. Wine apps, matched by process.env.WINEPREFIX) may connect to.
#
# Without a matching rule nothing is blocked: upstream's DefaultAction is
# "allow", and QueueBypass lets traffic through if the daemon is down
# (`systemctl stop opensnitchd` is therefore a quick way to lift all rules).
# Deny/reject rules win over any allow rule (including ones clicked in the
# UI), whatever their names sort to.
#
# The UI is installed but deliberately not autostarted: while it runs, every
# connection no rule matches (from any program, localhost included) pops up
# a prompt, and an unanswered prompt defaults to deny "until restart".
# Start it to see what an app connects to, then close it.
{
  services.opensnitch = {
    enable = true;

    # Test rule: dj.studio and every subdomain, any protocol (Chromium-based
    # apps can use HTTP/3 over UDP), from Wine only; curl, Firefox etc. are
    # unaffected.
    #
    # "Wine" = any program inside a Wine package in the store: wineserver
    # makes a Wine app's TCP connections on its behalf, the app process
    # itself (wine-preloader) sends its UDP. That covers every Wine build and
    # prefix; to single out one prefix, match process.env.WINEPREFIX instead.
    #
    # The whole domain rather than single hosts like update.dj.studio: the
    # subdomains share Cloudflare IPs, OpenSnitch names a connection after the
    # last DNS answer seen for its IP, and Chromium reuses open HTTP/2
    # connections across hosts on the same IP, so per-host rules misfire.
    # "reject" fails a connection at once; "deny" would drop it silently and
    # leave the app waiting for a timeout.
    rules."000-reject-dj.studio-from-wine" = {
      name = "000-reject-dj.studio-from-wine";
      enabled = true;
      action = "reject";
      duration = "always";
      operator = {
        type = "list";
        operand = "list";
        list = [
          { type = "regexp"; operand = "process.path"; sensitive = false; data = "^/nix/store/[^/]+-wine-[^/]+/"; }
          { type = "regexp"; operand = "dest.host"; sensitive = false; data = "^(.+\\.)?dj\\.studio$"; }
        ];
      };
    };
  };

  environment.systemPackages = [ pkgs.opensnitch-ui ];
}
