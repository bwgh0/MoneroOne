/* The public C API of tor, as feature/api/tor_api.h of tor 0.4.9.14 declares
 * it. TorPrivate.xcframework exports these functions and nothing else. */
#ifndef CTOR_H
#define CTOR_H

typedef struct tor_main_configuration_t tor_main_configuration_t;
typedef int tor_control_socket_t;
#define INVALID_TOR_CONTROL_SOCKET (-1)

tor_main_configuration_t *tor_main_configuration_new(void);
int tor_main_configuration_set_command_line(tor_main_configuration_t *cfg,
                                            int argc, char *argv[]);
/* An owning, authenticated controller connection. Tor exits when it closes. */
tor_control_socket_t tor_main_configuration_setup_control_socket(
                                            tor_main_configuration_t *cfg);
void tor_main_configuration_free(tor_main_configuration_t *cfg);
const char *tor_api_get_provider_version(void);
/* Blocks until tor exits. Only one tor may run in a process at a time. */
int tor_run_main(const tor_main_configuration_t *cfg);

#endif
