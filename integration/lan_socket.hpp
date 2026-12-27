// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <winsock2.h>
#include <array>
#include <cstdint>
#include <string>

namespace qr::lan {
using Datagram = std::array<std::uint8_t, 144>;

namespace detail {
// Return the address in host byte order. Zero is always outside the policy.
inline std::uint32_t address(const std::string &ip) noexcept {
    if (ip.size() < 7 || ip.size() > 15) return 0;
    std::size_t pos = 0;
    unsigned octets[4]{};
    for (unsigned i = 0; i < 4; ++i) {
        if (i && (pos == ip.size() || ip[pos++] != '.')) return 0;
        const auto start = pos;
        while (pos < ip.size() && ip[pos] >= '0' && ip[pos] <= '9') {
            if (pos > start && ip[start] == '0') return 0;
            octets[i] = octets[i] * 10 + (ip[pos++] - '0');
            if (octets[i] > 255) return 0;
        }
        if (pos == start) return 0;
    }
    const auto [a, b, c, d] = octets;
    if (pos != ip.size() || d == 0 || d == 255) return 0;
    const bool lan = a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
    const bool loopback = a == 127 && b == 0 && c == 0 && (d == 1 || d == 2);
    if (!lan && !loopback) return 0;
    return (a << 24) | (b << 16) | (c << 8) | d;
}
} // namespace detail

inline bool allowed(const std::string &ip) noexcept {
    return detail::address(ip) != 0;
}

// Construct, use and destroy on one owner thread. No caller buffers are retained.
// Filtering the source endpoint does not authenticate a peer.
class Socket {
    SOCKET socket_ = INVALID_SOCKET;
    bool started_ = false;
    bool host_ = false;
    sockaddr_in peer_{};

public:
    Socket() = default;
    Socket(const Socket &) = delete;
    Socket &operator=(const Socket &) = delete;
    ~Socket() { close(); }

    void close() noexcept {
        if (socket_ != INVALID_SOCKET) ::closesocket(socket_);
        socket_ = INVALID_SOCKET;
        if (started_) ::WSACleanup();
        started_ = false;
        host_ = false;
        peer_ = {};
    }

    // Both roles supply the host port. Failed replacement leaves the socket closed.
    bool open(bool host, const std::string &local, const std::string &remote, unsigned port) noexcept {
        close();
        const auto here = detail::address(local);
        const auto there = detail::address(remote);
        if (!here || !there || here == there || port < 1024 || port > 65535 ||
            ((here >> 24) == 127) != ((there >> 24) == 127)) return false;

        WSADATA version{};
        if (::WSAStartup(MAKEWORD(2, 2), &version) != 0) return false;
        started_ = true;
        socket_ = ::WSASocketW(AF_INET, SOCK_DGRAM, IPPROTO_UDP, nullptr, 0,
                               WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
        sockaddr_in bound{};
        bound.sin_family = AF_INET;
        bound.sin_addr.s_addr = ::htonl(here);
        bound.sin_port = host ? ::htons(static_cast<u_short>(port)) : 0;
        const BOOL exclusive = TRUE;
        u_long nonblocking = 1;
        if (socket_ == INVALID_SOCKET ||
            ::setsockopt(socket_, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
                         reinterpret_cast<const char *>(&exclusive), sizeof(exclusive)) == SOCKET_ERROR ||
            ::ioctlsocket(socket_, FIONBIO, &nonblocking) == SOCKET_ERROR ||
            ::bind(socket_, reinterpret_cast<const sockaddr *>(&bound), sizeof(bound)) == SOCKET_ERROR) {
            close();
            return false;
        }
        host_ = host;
        peer_.sin_family = AF_INET;
        peer_.sin_addr.s_addr = ::htonl(there);
        peer_.sin_port = host ? 0 : ::htons(static_cast<u_short>(port));
        return true;
    }

    // The host can reply only to the last accepted source port. Never queue a retry.
    bool send(const Datagram &data, unsigned port) noexcept {
        if (socket_ == INVALID_SOCKET || port < 1024 || port != ::ntohs(peer_.sin_port)) return false;
        const int size = static_cast<int>(data.size());
        return ::sendto(socket_, reinterpret_cast<const char *>(data.data()), size, 0,
                        reinterpret_cast<const sockaddr *>(&peer_), sizeof(peer_)) == size;
    }

    // One nonblocking read. Only 1 publishes data. Empty returns 0, discarded
    // input returns 2, and a closed socket or fatal read error returns -1.
    int receive(Datagram &data, unsigned &source_port) noexcept {
        data = {};
        source_port = 0;
        if (socket_ == INVALID_SOCKET) return -1;
        sockaddr_in from{};
        int length = sizeof(from);
        Datagram buffer{};
        const int size = static_cast<int>(buffer.size());
        const int count = ::recvfrom(socket_, reinterpret_cast<char *>(buffer.data()), size, 0,
                                     reinterpret_cast<sockaddr *>(&from), &length);
        if (count == SOCKET_ERROR) {
            const int error = ::WSAGetLastError();
            if (error == WSAEWOULDBLOCK) return 0;
            // UDP can report ICMP port unreachable while the other endpoint starts.
            if (error == WSAEMSGSIZE || error == WSAECONNRESET) return 2;
            close();
            return -1;
        }
        if (count != size || length != static_cast<int>(sizeof(from)) || from.sin_family != AF_INET ||
            from.sin_addr.s_addr != peer_.sin_addr.s_addr || ::ntohs(from.sin_port) < 1024 ||
            (!host_ && from.sin_port != peer_.sin_port)) return 2;
        if (host_) peer_.sin_port = from.sin_port;
        source_port = ::ntohs(from.sin_port);
        data = buffer;
        return 1;
    }
};
} // namespace qr::lan
