"""A stand-in desktop notification server for the verify run tier.

It owns org.freedesktop.Notifications on the session bus it is started on
(the private one of dbus-run-session) and appends one line per call to the
log named by its first argument: "Notify <id> <summary> | <body>" and
"Close <id>", or "Close <id> unknown" for an id it has not given out or has
closed. It shows nothing.

A test clicks a notification with Invoke(id) on the interface VERIFY:
"Invoke <id>", then, as a desktop does, the signal ActionInvoked(id,
"default") and NotificationClosed(id, 2). No signal goes for an id that
is not shown ("Invoke <id> unknown"), nor for one whose last Notify did
not offer the "default" action ("Invoke <id> without a default action"):
a desktop opens nothing on a click then.
"""

import sys

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

NAME = "org.freedesktop.Notifications"
PATH = "/org/freedesktop/Notifications"
VERIFY = "io.github.vampik33.shellherd.Verify"


class Server(dbus.service.Object):
    def __init__(self, bus, log):
        super().__init__(bus, PATH)
        self.log = log
        self.last = 0
        # The action keys of each notification shown, by id.
        self.live = {}

    def write(self, line):
        with open(self.log, "a", encoding="utf-8") as f:
            f.write(line + "\n")

    @dbus.service.method(NAME, in_signature="", out_signature="as")
    def GetCapabilities(self):
        return ["body", "actions"]

    @dbus.service.method(NAME, in_signature="", out_signature="ssss")
    def GetServerInformation(self):
        return ("shellherd-verify", "shellherd", "1", "1.2")

    @dbus.service.method(NAME, in_signature="susssasa{sv}i", out_signature="u")
    def Notify(self, app, replaces, icon, summary, body, actions, hints, timeout):
        nid = int(replaces) or self.last + 1
        self.last = max(self.last, nid)
        self.live[nid] = [str(k) for k in actions[0::2]]
        self.write(f"Notify {nid} {summary} | {body}")
        return dbus.UInt32(nid)

    @dbus.service.method(NAME, in_signature="u", out_signature="")
    def CloseNotification(self, nid):
        if int(nid) not in self.live:
            self.write(f"Close {int(nid)} unknown")
            return
        del self.live[int(nid)]
        self.write(f"Close {int(nid)}")
        self.NotificationClosed(nid, dbus.UInt32(3))

    @dbus.service.method(VERIFY, in_signature="u", out_signature="")
    def Invoke(self, nid):
        if int(nid) not in self.live:
            self.write(f"Invoke {int(nid)} unknown")
            return
        if "default" not in self.live[int(nid)]:
            self.write(f"Invoke {int(nid)} without a default action")
            return
        del self.live[int(nid)]
        self.write(f"Invoke {int(nid)}")
        self.ActionInvoked(nid, "default")
        self.NotificationClosed(nid, dbus.UInt32(2))

    @dbus.service.signal(NAME, signature="uu")
    def NotificationClosed(self, nid, reason):
        pass

    @dbus.service.signal(NAME, signature="us")
    def ActionInvoked(self, nid, key):
        pass


def main():
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    # The name is released when this object goes, so it lives until the end.
    name = dbus.service.BusName(NAME, bus, do_not_queue=True)
    server = Server(bus, sys.argv[1])
    GLib.MainLoop().run()
    del name, server


if __name__ == "__main__":
    main()
