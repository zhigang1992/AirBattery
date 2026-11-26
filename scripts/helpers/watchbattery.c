/*
 * watchbattery: print the battery state of the Apple Watches paired with an iPhone.
 *
 * Written for this modified build of AirBattery (2026) against the public libimobiledevice API
 * (companion_proxy.h, LGPL-2.1-or-later). Part of this program; licensed under the GNU Affero General Public
 * License v3, see the LICENSE file. No warranty.
 *
 * Usage: watchbattery <iPhone UDID>
 *
 * For every paired watch that answers all four queries, prints this block (the format AirBattery parses):
 *
 *   Checking watch <watch UDID>
 *   DeviceName: <text>
 *   ProductType: <text>
 *   BatteryCurrentCapacity: <0..100>
 *   BatteryIsCharging: true|false
 *
 * A watch with any missing or malformed value prints nothing, so a caller never sees a partial block.
 * Exit status: 0 at least one block printed, 1 no data, 2 usage, 3 iPhone not reachable. The whole run is
 * limited to TIMEOUT_SECONDS.
 */
#include <inttypes.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <libimobiledevice/companion_proxy.h>
#include <libimobiledevice/libimobiledevice.h>
#include <plist/plist.h>

#define TIMEOUT_SECONDS 20
#define CLIENT_LABEL "airbattery-watchbattery"
#define TEXT_MAX 256

static void on_timeout(int signum)
{
	(void)signum;
	_exit(1);
}

/*
 * Ask the iPhone's registry for one value of one watch. The service closes its connection after each reply,
 * so every query uses a new client. Returns an owned copy of the value, or NULL.
 */
static plist_t query_watch(idevice_t phone, const char *watch, const char *key)
{
	companion_proxy_client_t client = NULL;
	plist_t reply = NULL;
	plist_t result = NULL;

	if (companion_proxy_client_start_service(phone, &client, CLIENT_LABEL) != COMPANION_PROXY_E_SUCCESS) {
		return NULL;
	}
	if (companion_proxy_get_value_from_registry(client, watch, key, &reply) == COMPANION_PROXY_E_SUCCESS
	    && reply && plist_get_node_type(reply) == PLIST_DICT) {
		plist_t item = plist_dict_get_item(reply, key);
		if (item) {
			result = plist_copy(item);
		}
	}
	if (reply) {
		plist_free(reply);
	}
	companion_proxy_client_free(client);
	return result;
}

/* Copy a string value into a single printable line. */
static int read_text(idevice_t phone, const char *watch, const char *key, char out[TEXT_MAX])
{
	plist_t node = query_watch(phone, watch, key);
	char *text = NULL;
	int ok = 0;

	if (node && plist_get_node_type(node) == PLIST_STRING) {
		plist_get_string_val(node, &text);
	}
	if (text && text[0] != '\0') {
		snprintf(out, TEXT_MAX, "%s", text);
		for (char *c = out; *c; c++) {
			if ((unsigned char)*c < 0x20 || *c == 0x7f) {
				*c = ' ';
			}
		}
		ok = 1;
	}
	free(text);
	if (node) {
		plist_free(node);
	}
	return ok;
}

static int read_percentage(idevice_t phone, const char *watch, uint64_t *out)
{
	plist_t node = query_watch(phone, watch, "BatteryCurrentCapacity");
	int ok = 0;

	if (node && plist_get_node_type(node) == PLIST_UINT) {
		plist_get_uint_val(node, out);
		ok = *out <= 100;
	}
	if (node) {
		plist_free(node);
	}
	return ok;
}

static int read_flag(idevice_t phone, const char *watch, const char *key, int *out)
{
	plist_t node = query_watch(phone, watch, key);
	int ok = 0;

	if (node && plist_get_node_type(node) == PLIST_BOOLEAN) {
		uint8_t value = 0;
		plist_get_bool_val(node, &value);
		*out = value != 0;
		ok = 1;
	}
	if (node) {
		plist_free(node);
	}
	return ok;
}

int main(int argc, char *argv[])
{
	idevice_t phone = NULL;
	companion_proxy_client_t client = NULL;
	plist_t watches = NULL;
	int printed = 0;

	if (argc != 2 || argv[1][0] == '\0' || argv[1][0] == '-') {
		fprintf(stderr, "usage: watchbattery <iPhone UDID>\n");
		return 2;
	}
	signal(SIGPIPE, SIG_IGN);
	signal(SIGALRM, on_timeout);
	alarm(TIMEOUT_SECONDS);
	setvbuf(stdout, NULL, _IOLBF, 0); /* completed blocks survive a timeout */

	if (idevice_new_with_options(&phone, argv[1], IDEVICE_LOOKUP_USBMUX | IDEVICE_LOOKUP_NETWORK) != IDEVICE_E_SUCCESS) {
		fprintf(stderr, "watchbattery: iPhone not reachable\n");
		return 3;
	}

	if (companion_proxy_client_start_service(phone, &client, CLIENT_LABEL) == COMPANION_PROXY_E_SUCCESS) {
		if (companion_proxy_get_device_registry(client, &watches) != COMPANION_PROXY_E_SUCCESS) {
			watches = NULL;
		}
		companion_proxy_client_free(client);
	}

	if (watches && plist_get_node_type(watches) == PLIST_ARRAY) {
		uint32_t count = plist_array_get_size(watches);
		for (uint32_t i = 0; i < count; i++) {
			plist_t entry = plist_array_get_item(watches, i);
			char *watch = NULL;
			char name[TEXT_MAX], product[TEXT_MAX];
			uint64_t level = 0;
			int charging = 0;

			if (!entry || plist_get_node_type(entry) != PLIST_STRING) {
				continue;
			}
			plist_get_string_val(entry, &watch);
			if (watch
			    && read_text(phone, watch, "DeviceName", name)
			    && read_text(phone, watch, "ProductType", product)
			    && read_percentage(phone, watch, &level)
			    && read_flag(phone, watch, "BatteryIsCharging", &charging)) {
				printf("Checking watch %s\nDeviceName: %s\nProductType: %s\nBatteryCurrentCapacity: %" PRIu64 "\nBatteryIsCharging: %s\n",
				       watch, name, product, level, charging ? "true" : "false");
				printed++;
			}
			free(watch);
		}
	}

	if (watches) {
		plist_free(watches);
	}
	idevice_free(phone);
	return printed ? 0 : 1;
}
