#include "connection_reporter.hpp"

#include <cerrno>
#include <chrono>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <string>

#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

using namespace std::chrono_literals;

namespace
{
sockaddr_un unixAddress(const std::string& path)
{
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (path.size() >= sizeof(address.sun_path))
        throw std::runtime_error("Unix socket path is too long");
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
    return address;
}

void expectDatagram(int socket, const char* expected)
{
    char buffer[64] = {};
    const auto received = recv(socket, buffer, sizeof(buffer), 0);
    if (received < 0)
        throw std::runtime_error(std::string("recv failed: ") + std::strerror(errno));
    if (std::string(buffer, static_cast<size_t>(received)) != expected)
        throw std::runtime_error("unexpected connection-state datagram");
}

void expectNoDatagram(int socket)
{
    char buffer[64];
    const auto received = recv(socket, buffer, sizeof(buffer), 0);
    if (received >= 0)
        throw std::runtime_error("unexpected extra connection-state datagram");
    if (errno != EAGAIN && errno != EWOULDBLOCK)
        throw std::runtime_error(std::string("unexpected recv error: ") + std::strerror(errno));
}
} // namespace

int main()
{
    char directory[] = "/tmp/connection-reporter-XXXXXX";
    if (mkdtemp(directory) == nullptr)
        throw std::runtime_error(std::string("mkdtemp failed: ") + std::strerror(errno));
    const std::string path = std::string(directory) + "/status.sock";

    const int receiver = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (receiver < 0)
        throw std::runtime_error(std::string("socket failed: ") + std::strerror(errno));

    auto address = unixAddress(path);
    if (bind(receiver, reinterpret_cast<const sockaddr*>(&address), sizeof(address)) != 0)
        throw std::runtime_error(std::string("bind failed: ") + std::strerror(errno));

    timeval timeout{1, 0};
    if (setsockopt(receiver, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) != 0)
        throw std::runtime_error(std::string("setsockopt failed: ") + std::strerror(errno));

    ConnectionReporter reporter;
    reporter.configure(path);
    reporter.report(ConnectionState::disconnected);
    reporter.report(ConnectionState::connected);
    const auto start = std::chrono::steady_clock::now();
    reporter.report(ConnectionState::heartbeat, start);
    reporter.report(ConnectionState::heartbeat, start + 999ms);
    reporter.report(ConnectionState::heartbeat, start + 1s);

    expectDatagram(receiver, "DISCONNECTED\n");
    expectDatagram(receiver, "CONNECTED\n");
    expectDatagram(receiver, "HEARTBEAT\n");
    expectDatagram(receiver, "HEARTBEAT\n");

    timeout = timeval{0, 100'000};
    if (setsockopt(receiver, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) != 0)
        throw std::runtime_error(std::string("setsockopt failed: ") + std::strerror(errno));
    expectNoDatagram(receiver);

    const auto missingStart = std::chrono::steady_clock::now();
    reporter.configure(path + ".missing");
    reporter.report(ConnectionState::disconnected);
    if (std::chrono::steady_clock::now() - missingStart > 500ms)
        throw std::runtime_error("reporting to a missing socket blocked");

    close(receiver);
    unlink(path.c_str());
    rmdir(directory);
    std::cout << "Connection reporter tests passed\n";
    return 0;
}
