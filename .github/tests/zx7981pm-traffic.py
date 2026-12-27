"""Exercise the production counter and archive routines with a test clock and clients."""
from pathlib import Path
import os
import shlex
import subprocess
import tempfile

root = Path('package/fcm/fwxd/src')
user = (root / 'fwx_user.c').read_text()
api = (root / 'fwx_ubus.c').read_text()
hdr = (root / 'fwx_user.h').read_text()
kernel = (root.parent.parent / 'fwx/src/fwx_client.c').read_text()


def part(s, start, end):
    a = s.index(start)
    return s[a:s.index(end, a)]


src = r'''
#include <time.h>
#include <sys/types.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <assert.h>
#include <json-c/json.h>
#define LOG_ERROR(...)
#define LOG_DEBUG(...)
#define HOURS_PER_DAY 24
#define TOP_APP_PER_HOUR 3
#define MAX_MAC_LEN 32
#define MAX_IP_LEN 32
#define MAX_HOSTNAME_SIZE 64
#define MAX_NICKNAME_SIZE 64
#define API_CODE_SUCCESS 2000
#define fwx_gen_api_response_data(code, data) (data)
#define get_history_data_root_dir() "."
#define ensure_dir_exists(x) 0
#define get json_object_object_get
#define number(o,k) json_object_get_int64(get(o,k))
#define idx json_object_array_get_idx
typedef struct json_object json;
typedef struct {struct {long long up_bytes,down_bytes,up_pkts,down_pkts;} period_flow;} af_client_info_t;
static void carry(af_client_info_t *node){
'''+part(kernel,'/* Reports use whole KiB.', 'kfree(out);')+''' }
'''+part(hdr,'typedef struct traffic_stat','typedef struct daily_top_apps_stat')+'''
static traffic_stat_t g_global_hourly_traffic[24];
static u_int32_t g_global_traffic_date;
static time_t fake_now;
#define time(x) fake_now
typedef struct {char mac[32],ip[32],hostname[64],nickname[64];daily_hourly_stat_t daily_stats;} client_node_t;
static client_node_t clients[130];
#define list_for_each_entry(n, l, field) for(n=clients;n<clients+130;n++)
static int archives;
#define save_daily_stats_to_file(...) archives++
'''
src += part(user, 'static void get_date_string(u_int32_t timestamp, char *date_str, size_t len) {',
            'static void format_time_string')
src += part(user, 'u_int32_t get_today_start_timestamp(void) {', 'daily_hourly_stat_t *load_history_stat_from_file')
src += part(user, 'void save_global_traffic_stats_to_file(u_int32_t date) {', 'static int build_global_traffic_backup_path')
src += part(user, 'static void roll_global_traffic(', 'void check_and_archive_all_clients(')
src += part(user, 'void get_global_traffic_stats(traffic_stat_t *traffic_array) {', 'void delete_client_record_files(')
src += part(api, 'static struct json_object *read_traffic_hours(', 'typedef struct active_user_sort')
src += r'''
int main(void) {
    af_client_info_t node={0};
    long long kb=0;
    for(int i=0;i<1000;i++) {
        node.period_flow.up_bytes+=899;
        kb+=node.period_flow.up_bytes>>10;
        carry(&node);
    }
    assert(kb*1024+node.period_flow.up_bytes==899000 && node.period_flow.up_bytes<1024);
    setenv("TZ","America/Los_Angeles",1); tzset();
    struct tm clock={.tm_year=126,.tm_mon=2,.tm_mday=8,.tm_hour=23,.tm_min=59,.tm_isdst=-1};
    fake_now=mktime(&clock);
    u_int32_t yesterday=get_today_start_timestamp();
    record_hourly_traffic(get_today_stat(clients),23,1ULL<<34,12345);
    fake_now+=120;
    u_int32_t today=get_today_start_timestamp();
    assert(today-yesterday==23*3600);
    json *req=json_tokener_parse("{\"days\":3}");
    json *res=fwx_api_get_history_traffic_stats(req);
    json *list=get(res,"list");
    assert(number(idx(list,0),"available")==0);
    assert(number(idx(list,1),"date")==yesterday && number(idx(list,1),"available")==1);
    assert(number(idx(list,1),"total_bytes")==((1LL<<34)+12345));
    assert(number(idx(list,2),"available")==1 && number(idx(list,2),"total_bytes")==0);
    json_object_put(res);
    json_object_object_add(req,"date",json_object_new_int64(yesterday));
    for(int i=0;i<100;i++) {
        res=fwx_api_get_global_traffic_stats(req);
        assert(number(res,"available"));
        assert(number(get(idx(get(res,"hourly_traffic"),23),"traffic"),"up_bytes")==1LL<<34);
        assert(json_object_to_json_string(res));
        json_object_put(res);
    }
    for(int i=0;i<130;i++) {
        record_hourly_traffic(get_today_stat(clients+i),0,i+1,1);
    }
    assert(archives==1);
    roll_global_traffic(today);
    assert(g_global_hourly_traffic[0].down_bytes==130);
    assert(get_today_stat(clients)->hourly_traffic[0].up_bytes==1);
    res=fwx_api_get_daily_top_users(req);
    assert(number(res,"total_count")==130 && json_object_array_length(get(res,"users"))==8);
    json_object_put(res);
    json_object_object_add(req,"limit",json_object_new_int(500));
    res=fwx_api_get_daily_top_users(req);
    assert(json_object_array_length(get(res,"users"))==128 && number(idx(get(res,"users"),0),"total_bytes")==131);
    json_object_put(res);
    FILE *out=fopen("./global/stats/traffic_2026-03-08.json","w");
    fputs("{\"hourly_traffic\":[{}]}",out); fclose(out);
    res=fwx_api_get_global_traffic_stats(req);
    assert(!number(res,"available"));
    json_object_put(res);
    fake_now+=86400;
    record_hourly_traffic(get_today_stat(clients),0,1024,2048);
    assert(g_global_hourly_traffic[0].down_bytes==2048);
    res=fwx_api_get_history_traffic_stats(req);
    assert(number(idx(get(res,"list"),1),"down_bytes")==130);
    json_object_put(res); json_object_put(req);
    puts("C stats OK: KiB carry, midnight read/write, DST, 64-bit counters, missing/damaged archives, JSON ownership, device ranking");
}
'''
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    (work / "global/stats").mkdir(parents=True)
    (work / "test.c").write_text(src)
    flags = shlex.split(os.getenv("TRAFFIC_TEST_FLAGS", "-fsanitize=address,undefined -ljson-c"))
    subprocess.run([os.getenv("CC", "clang"), "-g", "-Wall", "-Werror=implicit-function-declaration",
                    "test.c", *flags, "-o", "test"], cwd=work, check=True)
    subprocess.run(["./test"], cwd=work, check=True)
