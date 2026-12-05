// Worker-process C shim: wall-clock time and one blocking loopback TCP
// connection with newline framing. The worker is single-threaded and purely
// synchronous (the harness ABI's design shape), so a buffered blocking reader
// is correct here — concurrency lives in the async host process.

#include <stdint.h>
#include <string.h>
#include <time.h>
#include <signal.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

void dodobit_shim_init(void) {
  signal(SIGPIPE, SIG_IGN);
}

int64_t dodobit_shim_now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int32_t dodobit_shim_tcp_connect(int32_t port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    return -1;
  }
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons((uint16_t)port);
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
    close(fd);
    return -1;
  }
  return (int32_t)fd;
}

int32_t dodobit_shim_tcp_send_all(int32_t fd, const char *data, int32_t len) {
  int32_t sent = 0;
  while (sent < len) {
    ssize_t n = send((int)fd, data + sent, (size_t)(len - sent), 0);
    if (n <= 0) {
      return -1;
    }
    sent += (int32_t)n;
  }
  return sent;
}

// Buffered newline reader. The worker has exactly one seam connection and one
// reader, so a static buffer is safe.
int32_t dodobit_shim_tcp_recv_line(int32_t fd, char *buf, int32_t max) {
  static char rbuf[65536];
  static int32_t rpos = 0;
  static int32_t rlen = 0;
  int32_t total = 0;
  for (;;) {
    if (rpos >= rlen) {
      ssize_t n = recv((int)fd, rbuf, sizeof(rbuf), 0);
      if (n <= 0) {
        return -1;
      }
      rpos = 0;
      rlen = (int32_t)n;
    }
    char *nl = memchr(rbuf + rpos, '\n', (size_t)(rlen - rpos));
    if (nl != NULL) {
      int32_t piece = (int32_t)(nl - (rbuf + rpos));
      if (total + piece > max) {
        return -2;
      }
      memcpy(buf + total, rbuf + rpos, (size_t)piece);
      total += piece;
      rpos += piece + 1; // skip the newline
      return total;
    }
    int32_t piece = rlen - rpos;
    if (total + piece > max) {
      return -2;
    }
    memcpy(buf + total, rbuf + rpos, (size_t)piece);
    total += piece;
    rpos = rlen;
  }
}

void dodobit_shim_tcp_close(int32_t fd) {
  close((int)fd);
}

// Control channel (fd 0/1): buffered stdin line reader + raw byte writer.
// The worker prints protocol ONLY through dodobit_shim_write_all; stdout is
// never touched by MoonBit's println.

static char stdin_buf[65536];
static int32_t stdin_pos = 0;
static int32_t stdin_len = 0;

int32_t dodobit_shim_stdin_line(char *buf, int32_t max) {
  int32_t total = 0;
  for (;;) {
    if (stdin_pos >= stdin_len) {
      ssize_t n = read(0, stdin_buf, sizeof(stdin_buf));
      if (n <= 0) {
        return -1;
      }
      stdin_pos = 0;
      stdin_len = (int32_t)n;
    }
    char *nl = memchr(stdin_buf + stdin_pos, '\n', (size_t)(stdin_len - stdin_pos));
    if (nl != NULL) {
      int32_t piece = (int32_t)(nl - (stdin_buf + stdin_pos));
      if (total + piece > max) {
        return -2;
      }
      memcpy(buf + total, stdin_buf + stdin_pos, (size_t)piece);
      total += piece;
      stdin_pos += piece + 1;
      return total;
    }
    int32_t piece = stdin_len - stdin_pos;
    if (total + piece > max) {
      return -2;
    }
    memcpy(buf + total, stdin_buf + stdin_pos, (size_t)piece);
    total += piece;
    stdin_pos = stdin_len;
  }
}

int32_t dodobit_shim_write_all(int32_t fd, const char *data, int32_t len) {
  int32_t written = 0;
  while (written < len) {
    ssize_t n = write((int)fd, data + written, (size_t)(len - written));
    if (n <= 0) {
      return -1;
    }
    written += (int32_t)n;
  }
  return written;
}
