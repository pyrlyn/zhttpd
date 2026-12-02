/* Userspace TLS 1.3 record sealing: see tls_tx.c. */
#ifndef ZHTTP_TLS_TX_H
#define ZHTTP_TLS_TX_H
#include <openssl/ssl.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

/* Read-only window of a file that is being sent. The mapping outlives a
 * close of the descriptor, so it belongs to whoever sends the file. */
typedef struct zhttp_map {
    uint8_t *base;
    uint64_t off;
    size_t len;
} zhttp_map;
const uint8_t *zhttp_map_file(zhttp_map *m, int fd, uint64_t at, uint64_t left, size_t n);
void zhttp_unmap_file(zhttp_map *m);

int zhttp_tx_attach(SSL *ssl, int hold);
int zhttp_tx_attached(SSL *ssl);
int zhttp_tx_sealing(SSL *ssl);
int zhttp_tx_ready(SSL *ssl);
void zhttp_tx_prepare_write(SSL *ssl);
int zhttp_tx_seal_frame(SSL *ssl, const uint8_t *head, size_t hn, const uint8_t *data, size_t n);
ssize_t zhttp_tx_send_file(SSL *ssl, const uint8_t *head, size_t hn, int fd, uint64_t off, uint64_t left,
                           size_t want);
void zhttp_tx_end_file(SSL *ssl);
int zhttp_tx_flush(SSL *ssl);
#endif
