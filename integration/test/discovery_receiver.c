#include <arpa/inet.h>
#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static volatile sig_atomic_t should_stop = 0;

static void stop_receiver(int signal_number)
{
    (void)signal_number;
    should_stop = 1;
}

static long long monotonic_nanoseconds(void)
{
    struct timespec now = {0};
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0)
        return 0;
    return (long long)now.tv_sec * 1000000000LL + now.tv_nsec;
}

static int receive_packets(unsigned short port, const char *output_path)
{
    const int descriptor = socket(AF_INET, SOCK_DGRAM, 0);
    if (descriptor < 0)
    {
        perror("socket");
        return 1;
    }

    const int enabled = 1;
    setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));

    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    address.sin_port = htons(port);
    if (bind(descriptor, (const struct sockaddr *)&address, sizeof(address)) != 0)
    {
        perror("bind");
        close(descriptor);
        return 1;
    }

    struct timeval timeout = {0, 250000};
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

    FILE *output = fopen(output_path, "w");
    if (output == NULL)
    {
        perror("fopen");
        close(descriptor);
        return 1;
    }

    signal(SIGTERM, stop_receiver);
    signal(SIGINT, stop_receiver);

    unsigned char previous[2048] = {0};
    ssize_t previous_length = -1;
    long long previous_at = 0;
    unsigned char packet[2048];

    while (!should_stop)
    {
        const ssize_t length = recv(descriptor, packet, sizeof(packet), 0);
        if (length < 0)
        {
            if (errno == EINTR)
                continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            perror("recv");
            break;
        }

        const long long now = monotonic_nanoseconds();
        const bool duplicate = length == previous_length && now - previous_at < 750000000LL &&
                               memcmp(packet, previous, (size_t)length) == 0;
        if (!duplicate)
        {
            fprintf(output, "%lld %zd\n", now, length);
            fflush(output);
            memcpy(previous, packet, (size_t)length);
            previous_length = length;
            previous_at = now;
        }
    }

    fclose(output);
    close(descriptor);
    return 0;
}

static int send_datagram(const char *socket_path, const char *message)
{
    const int descriptor = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (descriptor < 0)
    {
        perror("socket");
        return 1;
    }

    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    if (strlen(socket_path) >= sizeof(address.sun_path))
    {
        fprintf(stderr, "socket path is too long\n");
        close(descriptor);
        return 1;
    }
    strcpy(address.sun_path, socket_path);

    char payload[128];
    const int payload_length = snprintf(payload, sizeof(payload), "%s\n", message);
    if (payload_length < 0 || payload_length >= (int)sizeof(payload))
    {
        fprintf(stderr, "message is too long\n");
        close(descriptor);
        return 1;
    }

    const ssize_t sent = sendto(
        descriptor,
        payload,
        (size_t)payload_length,
        0,
        (const struct sockaddr *)&address,
        sizeof(address)
    );
    close(descriptor);
    if (sent != payload_length)
    {
        perror("sendto");
        return 1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 4 && strcmp(argv[1], "--receive") == 0)
        return receive_packets((unsigned short)strtoul(argv[2], NULL, 10), argv[3]);
    if (argc == 4 && strcmp(argv[1], "--send") == 0)
        return send_datagram(argv[2], argv[3]);

    fprintf(stderr, "usage: %s --receive <port> <output> | --send <socket> <message>\n", argv[0]);
    return 2;
}
