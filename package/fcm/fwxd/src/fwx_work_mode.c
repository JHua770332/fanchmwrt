// SPDX-License-Identifier: GPL-2.0-or-later
#include "fwx.h"
#include "fwx_utils.h"
#include "fwx_network.h"
#include "network_internal.h"

/* CPE uses the existing gateway datapath. Leave all QModem-owned interfaces
 * alone so it can recreate them (including their original metrics) on hotplug. */
static const char *adjust_wan(struct interface_config *cfg, section *s, bool enable)
{
    if (!s || !visible(s))
        return NULL;
    const char *saved = opt(s, "fwx_saved_metric");
    const char *metric = opt(s, "metric");
    if (enable) {
        if (cellular_interface(s) || *saved || eq(metric, CPE_BACKUP_METRIC))
            return NULL;
        if ((*metric && strspn(metric, "0123456789") != strlen(metric)) ||
            set_opt(s, "fwx_saved_metric", *metric ? metric : "unset") ||
            set_opt(s, "metric", CPE_BACKUP_METRIC))
            return "save_failed";
    } else {
        if (!*saved)
            return NULL;
        /* An edit in advanced mode takes precedence over our backup. */
        if ((eq(metric, CPE_BACKUP_METRIC) && !cellular_interface(s) &&
             set_opt(s, "metric", eq(saved, "unset") ? NULL : saved)) ||
            set_opt(s, "fwx_saved_metric", NULL))
            return "save_failed";
    }
    cfg->changed[NETWORK] = true;
    return NULL;
}

static const char *change_profile(struct interface_config *cfg, section *settings, json *req)
{
    json *value = field(req, "work_mode");
    if (!json_object_is_type(value, json_type_int) ||
        (json_object_get_int64(value) != 0 && json_object_get_int64(value) != 1))
        return "bad_request";
    int mode = json_object_get_int(value);
    json *choice = field(req, "cpe");
    if (choice && !json_object_is_type(choice, json_type_boolean))
        return "bad_request";
    bool cpe = json_object_get_boolean(choice);
    if (mode && cpe)
        return "bad_request";

    struct uci_package *net = cfg->pkg[NETWORK];
    section *wan = uci_lookup_section(cfg->ctx, net, "wan");
    section *wan6 = uci_lookup_section(cfg->ctx, net, "wan6");
    bool linked = wan6 && eq(opt(wan6, "proto"), "dhcpv6") &&
                  (eq(device_of(wan6), "@wan") ||
                   (wan && *device_of(wan) && eq(device_of(wan6), device_of(wan))));
    if (cpe) {
        struct uci_element *e;
        uci_foreach_element(&net->sections, e) {
            section *s = uci_to_section(e);
            if (visible(s) && cellular_interface(s) && !eq(opt(s, "auto"), "0") &&
                !eq(opt(s, "disabled"), "1") && strtoul(opt(s, "metric"), NULL, 10) >= strtoul(CPE_BACKUP_METRIC, NULL, 10))
                return "metric_conflict";
        }
    }
    const char *error = adjust_wan(cfg, wan, cpe);
    if (!error && (!cpe || (linked && wan && !cellular_interface(wan))))
        error = adjust_wan(cfg, wan6, cpe);
    if (error)
        return error;
    if (set_opt(settings, "work_mode", mode ? "1" : "0") ||
        set_opt(settings, "cpe", cpe ? "1" : NULL))
        return "save_failed";
    cfg->changed[FWX_SETTINGS] = true;
    error = apply_interface_config(cfg);
    if (!error || eq(error, "reload_failed"))
        update_fwx_proc_u32_value("work_mode", mode);
    return error;
}

static json *profile_request(json *req, bool write)
{
    struct interface_config cfg = {0};
    section *settings = load_work_config(&cfg) ? NULL :
                        uci_lookup_section(cfg.ctx, cfg.pkg[FWX_SETTINGS], "network");
    const char *error = !settings ? "load_failed" : NULL;
    if (!error && write)
        error = change_profile(&cfg, settings, req);
    json *data = NULL;
    if (!error) {
        data = json_object_new_object();
        bool bypass = eq(opt(settings, "work_mode"), "1");
        json_object_object_add(data, "work_mode", json_object_new_int(bypass ? 1 : 0));
        json_object_object_add(data, "cpe", json_object_new_boolean(!bypass && eq(opt(settings, "cpe"), "1")));
        append_default_devices(data);
    }
    if (cfg.ctx)
        uci_free_context(cfg.ctx);
    json *reply = fwx_gen_api_response_data(error ? API_CODE_ERROR : API_CODE_SUCCESS, data);
    if (error)
        put_text(reply, "message", error);
    return reply;
}

json *fwx_api_get_work_mode(json *req)
{
    return profile_request(req, false);
}

json *fwx_api_set_work_mode(json *req)
{
    return profile_request(req, true);
}
