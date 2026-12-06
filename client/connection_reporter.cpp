/***
    This file is part of snapcast
    Copyright (C) 2014-2025  Johannes Pohl

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
***/

#include "connection_reporter.hpp"

#include <cstdlib>
#include <cstring>
#include <utility>

#include <fcntl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace
{
constexpr auto HEARTBEAT_INTERVAL = std::chrono::seconds(1);

const char* wireValue(ConnectionState state)
{
    switch (state)
    {
        case ConnectionState::disconnected:
            return "DISCONNECTED\n";
        case ConnectionState::connected:
            return "CONNECTED\n";
        case ConnectionState::heartbeat:
            return "HEARTBEAT\n";
    }
    return "";
}
} // namespace

void ConnectionReporter::configureFromEnvironment()
{
    const char* path = std::getenv("SNAPCAST_CONNECTION_STATUS_SOCKET");
    configure(path == nullptr ? "" : path);
}

void ConnectionReporter::configure(std::string socketPath)
{
    socketPath_ = std::move(socketPath);
}

void ConnectionReporter::report(ConnectionState state)
{
    report(state, std::chrono::steady_clock::now());
}

void ConnectionReporter::report(ConnectionState state, std::chrono::steady_clock::time_point now)
{
    if (state == ConnectionState::heartbeat)
    {
        if (lastHeartbeatSent_.has_value() && now < *lastHeartbeatSent_ + HEARTBEAT_INTERVAL)
            return;
        lastHeartbeatSent_ = now;
    }
    else
    {
        lastHeartbeatSent_.reset();
    }
    send(state);
}

void ConnectionReporter::send(ConnectionState state)
{
    if (socketPath_.empty())
        return;

    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (socketPath_.size() >= sizeof(address.sun_path))
        return;
    std::memcpy(address.sun_path, socketPath_.c_str(), socketPath_.size() + 1);

    const int descriptor = ::socket(AF_UNIX, SOCK_DGRAM, 0);
    if (descriptor < 0)
        return;

    const int flags = ::fcntl(descriptor, F_GETFL, 0);
    if (flags >= 0)
        ::fcntl(descriptor, F_SETFL, flags | O_NONBLOCK);
    ::fcntl(descriptor, F_SETFD, FD_CLOEXEC);

    const char* message = wireValue(state);
    ::sendto(
        descriptor,
        message,
        std::strlen(message),
        0,
        reinterpret_cast<const sockaddr*>(&address),
        sizeof(address)
    );
    ::close(descriptor);
}
