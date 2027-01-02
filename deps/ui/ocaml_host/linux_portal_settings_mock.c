/* Minimal mock org.freedesktop.portal.Desktop / org.freedesktop.portal.Settings
   server over GDBus for automated Linux portal tests. */

#include <gio/gio.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef enum {
  MODE_V2,
  MODE_V1,
  MODE_HANG
} MockMode;

typedef struct {
  MockMode mode;
  int color_scheme;
  int reduced_motion;
  GMainLoop *loop;
  GDBusConnection *conn;
  GDBusNodeInfo *node_info;
  guint reg_id;
  guint stdin_watch;
  gboolean ready;
  GList *held_invocations;
} MockState;

static const gchar V2_XML[] =
    "<node>"
    "  <interface name='org.freedesktop.portal.Settings'>"
    "    <method name='ReadOne'>"
    "      <arg type='s' name='namespace' direction='in'/>"
    "      <arg type='s' name='key' direction='in'/>"
    "      <arg type='v' name='value' direction='out'/>"
    "    </method>"
    "    <signal name='SettingChanged'>"
    "      <arg type='s' name='namespace'/>"
    "      <arg type='s' name='key'/>"
    "      <arg type='v' name='value'/>"
    "    </signal>"
    "  </interface>"
    "</node>";

static const gchar V1_XML[] =
    "<node>"
    "  <interface name='org.freedesktop.portal.Settings'>"
    "    <method name='Read'>"
    "      <arg type='s' name='namespace' direction='in'/>"
    "      <arg type='s' name='key' direction='in'/>"
    "      <arg type='v' name='value' direction='out'/>"
    "    </method>"
    "    <signal name='SettingChanged'>"
    "      <arg type='s' name='namespace'/>"
    "      <arg type='s' name='key'/>"
    "      <arg type='v' name='value'/>"
    "    </signal>"
    "  </interface>"
    "</node>";

static void handle_method_call(GDBusConnection *connection,
                               const gchar *sender,
                               const gchar *object_path,
                               const gchar *interface_name,
                               const gchar *method_name,
                               GVariant *parameters,
                               GDBusMethodInvocation *invocation,
                               gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  MockState *state = (MockState *)user_data;

  if (state->mode == MODE_HANG) {
    state->held_invocations =
        g_list_prepend(state->held_invocations, g_object_ref(invocation));
    return;
  }

  const gchar *ns = NULL;
  const gchar *key = NULL;
  g_variant_get(parameters, "(&s&s)", &ns, &key);

  int val = -1;
  if (g_strcmp0(ns, "org.freedesktop.appearance") == 0) {
    if (g_strcmp0(key, "color-scheme") == 0) {
      val = state->color_scheme;
    } else if (g_strcmp0(key, "reduced-motion") == 0) {
      val = state->reduced_motion;
    }
  }

  if (val < 0) {
    g_dbus_method_invocation_return_dbus_error(
        invocation,
        "org.freedesktop.portal.Error.NotFound",
        "Requested setting not found");
    return;
  }

  if (g_strcmp0(method_name, "ReadOne") == 0) {
    g_dbus_method_invocation_return_value(
        invocation,
        g_variant_new("(v)", g_variant_new_uint32((guint32)val)));
  } else if (g_strcmp0(method_name, "Read") == 0) {
    /* Legacy org.freedesktop.portal.Settings.Read double-wraps its variant. */
    g_dbus_method_invocation_return_value(
        invocation,
        g_variant_new("(v)",
                      g_variant_new_variant(g_variant_new_uint32((guint32)val))));
  } else {
    g_dbus_method_invocation_return_dbus_error(
        invocation,
        "org.freedesktop.DBus.Error.UnknownMethod",
        "Unknown method");
  }
}

static const GDBusInterfaceVTable interface_vtable = {
  handle_method_call,
  NULL,
  NULL,
  {0}
};

static gboolean on_stdin_ready(GIOChannel *channel, GIOCondition cond, gpointer user_data) {
  MockState *state = (MockState *)user_data;
  if (cond & (G_IO_HUP | G_IO_ERR | G_IO_NVAL)) {
    state->stdin_watch = 0;
    g_main_loop_quit(state->loop);
    return G_SOURCE_REMOVE;
  }

  gchar *line = NULL;
  gsize len = 0;
  GError *err = NULL;
  GIOStatus status = g_io_channel_read_line(channel, &line, &len, NULL, &err);
  if (err) g_error_free(err);
  if (status != G_IO_STATUS_NORMAL || !line) {
    g_free(line);
    if (status == G_IO_STATUS_EOF || status == G_IO_STATUS_ERROR) {
      state->stdin_watch = 0;
      g_main_loop_quit(state->loop);
      return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
  }

  g_strstrip(line);
  if (strcmp(line, "quit") == 0) {
    g_free(line);
    state->stdin_watch = 0;
    g_main_loop_quit(state->loop);
    return G_SOURCE_REMOVE;
  }

  char ns[128] = {0};
  char key[128] = {0};
  char kind[16] = {0};
  char payload[128] = {0};
  if (sscanf(line, "emit %127s %127s %15s %127s", ns, key, kind, payload) == 4 &&
      state->conn != NULL) {
    GVariant *val = NULL;
    if (strcmp(kind, "u") == 0) {
      val = g_variant_new_uint32((guint32)strtoul(payload, NULL, 10));
    } else if (strcmp(kind, "s") == 0) {
      val = g_variant_new_string(payload);
    }
    if (val != NULL) {
      g_dbus_connection_emit_signal(
          state->conn,
          NULL,
          "/org/freedesktop/portal/desktop",
          "org.freedesktop.portal.Settings",
          "SettingChanged",
          g_variant_new("(ssv)", ns, key, val),
          NULL);
      g_dbus_connection_flush_sync(state->conn, NULL, NULL);
      fputs("EMITTED\n", stdout);
      fflush(stdout);
    }
  }

  g_free(line);
  return G_SOURCE_CONTINUE;
}

static void on_bus_acquired(GDBusConnection *connection, const gchar *name, gpointer user_data) {
  (void)name;
  MockState *state = (MockState *)user_data;
  state->conn = connection;
  GError *err = NULL;
  state->reg_id = g_dbus_connection_register_object(
      connection,
      "/org/freedesktop/portal/desktop",
      state->node_info->interfaces[0],
      &interface_vtable,
      state,
      NULL,
      &err);
  if (err) {
    fprintf(stderr, "mock register_object failed: %s\n", err->message);
    g_error_free(err);
    g_main_loop_quit(state->loop);
  }
}

static void on_name_acquired(GDBusConnection *connection, const gchar *name, gpointer user_data) {
  (void)connection;
  (void)name;
  MockState *state = (MockState *)user_data;
  state->ready = TRUE;
  fputs("READY\n", stdout);
  fflush(stdout);
}

static void on_name_lost(GDBusConnection *connection, const gchar *name, gpointer user_data) {
  (void)connection;
  (void)name;
  MockState *state = (MockState *)user_data;
  g_main_loop_quit(state->loop);
}

static int run_spoof(int color_scheme, int reduced_motion) {
  const char *addr = getenv("DBUS_SESSION_BUS_ADDRESS");
  if (!addr || !*addr) {
    fprintf(stderr, "spoof: DBUS_SESSION_BUS_ADDRESS not set\n");
    return 2;
  }

  GError *err = NULL;
  GDBusConnection *conn = g_dbus_connection_new_for_address_sync(
      addr,
      (GDBusConnectionFlags)(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                             G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
      NULL,
      NULL,
      &err);
  if (!conn) {
    fprintf(stderr, "spoof: connect failed: %s\n", err ? err->message : "unknown");
    if (err) g_error_free(err);
    return 2;
  }

  const gchar *self_name = g_dbus_connection_get_unique_name(conn);
  gchar *portal_owner = NULL;
  GVariant *owner_res = g_dbus_connection_call_sync(
      conn,
      "org.freedesktop.DBus",
      "/org/freedesktop/DBus",
      "org.freedesktop.DBus",
      "GetNameOwner",
      g_variant_new("(s)", "org.freedesktop.portal.Desktop"),
      G_VARIANT_TYPE("(s)"),
      G_DBUS_CALL_FLAGS_NONE,
      1000,
      NULL,
      NULL);
  if (owner_res) {
    g_variant_get(owner_res, "(s)", &portal_owner);
    g_variant_unref(owner_res);
  }

  GVariant *names_res = g_dbus_connection_call_sync(
      conn,
      "org.freedesktop.DBus",
      "/org/freedesktop/DBus",
      "org.freedesktop.DBus",
      "ListNames",
      NULL,
      G_VARIANT_TYPE("(as)"),
      G_DBUS_CALL_FLAGS_NONE,
      1000,
      NULL,
      &err);
  if (!names_res) {
    fprintf(stderr, "spoof: ListNames failed: %s\n", err ? err->message : "unknown");
    if (err) g_error_free(err);
    g_free(portal_owner);
    g_object_unref(conn);
    return 2;
  }

  GVariantIter *iter = NULL;
  g_variant_get(names_res, "(as)", &iter);
  const gchar *peer = NULL;
  int directed_targets = 0;
  while (g_variant_iter_loop(iter, "&s", &peer)) {
    if (!peer || peer[0] != ':') continue;
    if (self_name && g_strcmp0(peer, self_name) == 0) continue;
    if (portal_owner && g_strcmp0(peer, portal_owner) == 0) continue;
    directed_targets++;

    /* Attempt to spoof NameOwnerChanged directly to the peer. */
    if (self_name) {
      g_dbus_connection_emit_signal(
          conn,
          peer,
          "/org/freedesktop/DBus",
          "org.freedesktop.DBus",
          "NameOwnerChanged",
          g_variant_new("(sss)", "org.freedesktop.portal.Desktop", "", self_name),
          NULL);
    }

    /* Send directed (unicast) spoofed SettingChanged signals bypassing AddMatch. */
    if (color_scheme >= 0) {
      g_dbus_connection_emit_signal(
          conn,
          peer,
          "/org/freedesktop/portal/desktop",
          "org.freedesktop.portal.Settings",
          "SettingChanged",
          g_variant_new("(ssv)",
                        "org.freedesktop.appearance",
                        "color-scheme",
                        g_variant_new_uint32((guint32)color_scheme)),
          NULL);
    }
    if (reduced_motion >= 0) {
      g_dbus_connection_emit_signal(
          conn,
          peer,
          "/org/freedesktop/portal/desktop",
          "org.freedesktop.portal.Settings",
          "SettingChanged",
          g_variant_new("(ssv)",
                        "org.freedesktop.appearance",
                        "reduced-motion",
                        g_variant_new_uint32((guint32)reduced_motion)),
          NULL);
    }
  }
  g_variant_iter_free(iter);
  g_variant_unref(names_res);

  /* Also emit broadcast spoofed signals. */
  if (color_scheme >= 0) {
    g_dbus_connection_emit_signal(
        conn,
        NULL,
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.Settings",
        "SettingChanged",
        g_variant_new("(ssv)",
                      "org.freedesktop.appearance",
                      "color-scheme",
                      g_variant_new_uint32((guint32)color_scheme)),
        NULL);
  }
  if (reduced_motion >= 0) {
    g_dbus_connection_emit_signal(
        conn,
        NULL,
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.Settings",
        "SettingChanged",
        g_variant_new("(ssv)",
                      "org.freedesktop.appearance",
                      "reduced-motion",
                      g_variant_new_uint32((guint32)reduced_motion)),
        NULL);
  }

  g_dbus_connection_flush_sync(conn, NULL, NULL);
  g_free(portal_owner);
  g_dbus_connection_close_sync(conn, NULL, NULL);
  g_object_unref(conn);

  if (directed_targets == 0) {
    fprintf(stderr, "spoof: found no target peer connections\n");
    return 1;
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 4) {
    fprintf(stderr, "Usage: %s <v2|v1|hang|spoof> <color-scheme|-1> <reduced-motion|-1>\n", argv[0]);
    return 2;
  }

  if (strcmp(argv[1], "spoof") == 0) {
    return run_spoof(atoi(argv[2]), atoi(argv[3]));
  }

  MockState state = {0};
  if (strcmp(argv[1], "v2") == 0) state.mode = MODE_V2;
  else if (strcmp(argv[1], "v1") == 0) state.mode = MODE_V1;
  else if (strcmp(argv[1], "hang") == 0) state.mode = MODE_HANG;
  else {
    fprintf(stderr, "Unknown mode: %s\n", argv[1]);
    return 2;
  }
  state.color_scheme = atoi(argv[2]);
  state.reduced_motion = atoi(argv[3]);

  const gchar *xml = (state.mode == MODE_V1) ? V1_XML : V2_XML;
  GError *err = NULL;
  state.node_info = g_dbus_node_info_new_for_xml(xml, &err);
  if (!state.node_info) {
    fprintf(stderr, "Failed to parse introspection XML: %s\n", err ? err->message : "unknown");
    if (err) g_error_free(err);
    return 2;
  }

  state.loop = g_main_loop_new(NULL, FALSE);
  GIOChannel *stdin_ch = g_io_channel_unix_new(STDIN_FILENO);
  state.stdin_watch = g_io_add_watch(
      stdin_ch,
      (GIOCondition)(G_IO_IN | G_IO_HUP | G_IO_ERR | G_IO_NVAL),
      on_stdin_ready,
      &state);
  g_io_channel_unref(stdin_ch);

  guint owner_id = g_bus_own_name(
      G_BUS_TYPE_SESSION,
      "org.freedesktop.portal.Desktop",
      G_BUS_NAME_OWNER_FLAGS_NONE,
      on_bus_acquired,
      on_name_acquired,
      on_name_lost,
      &state,
      NULL);

  g_main_loop_run(state.loop);

  g_bus_unown_name(owner_id);
  if (state.stdin_watch) g_source_remove(state.stdin_watch);
  if (state.conn && state.reg_id) {
    g_dbus_connection_unregister_object(state.conn, state.reg_id);
  }
  g_list_free_full(state.held_invocations, g_object_unref);
  g_dbus_node_info_unref(state.node_info);
  g_main_loop_unref(state.loop);
  return state.ready ? 0 : 1;
}
