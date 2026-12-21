#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

/* Separate writes can coalesce on a stream. Limit each real read instead. */
static ssize_t
receive_one_byte(int fd, struct msghdr *msg, int flags)
{
   size_t length = msg->msg_iov[0].iov_len;
   if (length > 1)
      msg->msg_iov[0].iov_len = 1;
   ssize_t result = recvmsg(fd, msg, flags);
   msg->msg_iov[0].iov_len = length;
   return result;
}

#define recvmsg receive_one_byte
#include "server/render_socket.c"

/* The two implementations have private names in common. */
#define get_received_fds proxy_get_received_fds
#define socket_state proxy_socket_state
#define SOCKET_STATE_FIRST_MSG PROXY_STATE_FIRST_MSG
#define SOCKET_STATE_HEADER PROXY_STATE_HEADER
#define SOCKET_STATE_DATA PROXY_STATE_DATA
#include "src/proxy/proxy_socket.c"
#undef recvmsg

#define CHECK(expr) do { \
   if (!(expr)) { \
      fprintf(stderr, "FAIL: %s (line %d)\n", #expr, __LINE__); \
      return 1; \
   } \
} while (0)

int main(void)
{
   alarm(10);
   int sockets[2], ends[2];
   CHECK(proxy_socket_pair(sockets));
   struct proxy_socket proxy;
   struct render_socket render;
   proxy_socket_init(&proxy, sockets[0]);
   render_socket_init(&render, sockets[1]);
   CHECK(!proxy.is_seqpacket && !render.is_seqpacket);
   CHECK(pipe(ends) == 0);

   const char request[] = "Venus request";
   const char reply[] = "reply";
   char data[64] = {0};
   size_t size = 0;
   int count = 0, reader = -1, writer = -1;

   CHECK(proxy_socket_send_request_with_fds(&proxy, request, sizeof(request), &ends[0], 1));
   close(ends[0]);
   CHECK(render_socket_receive_request_with_fds(&render, data, sizeof(data), &size,
                                                &reader, 1, &count));
   CHECK(size == sizeof(request) && !memcmp(data, request, size));
   CHECK(count == 1 && reader >= 0);

   count = 0;
   CHECK(render_socket_send_reply_with_fds(&render, reply, sizeof(reply), &ends[1], 1));
   close(ends[1]);
   CHECK(proxy_socket_receive_reply_with_fds(&proxy, data, sizeof(reply), &writer, 1, &count));
   CHECK(!memcmp(data, reply, sizeof(reply)));
   CHECK(count == 1 && writer >= 0);

   char byte;
   CHECK(write(writer, "V", 1) == 1);
   CHECK(read(reader, &byte, 1) == 1 && byte == 'V');
   close(reader);
   close(writer);
   render_socket_fini(&render);
   proxy_socket_fini(&proxy);
   puts("Venus stream socket round trip: PASS");
   return 0;
}
