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

#include "common/message/codec_header.hpp"
#include "common/message/error.hpp"
#include "common/message/pcm_chunk.hpp"
#include "common/message/time.hpp"
#include "common/sample_format.hpp"
#include "server/stream_session.hpp"

#include <boost/asio/buffer.hpp>
#include <boost/asio/io_context.hpp>
#include <catch2/catch_test_macros.hpp>

#include <deque>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace
{
class NullStreamMessageReceiver final : public StreamMessageReceiver
{
public:
    void onMessageReceived(const std::shared_ptr<StreamSession>&, const msg::BaseMessage&, char*) override
    {
    }

    void onDisconnect(StreamSession*) override
    {
    }
};

class StalledStreamSession final : public StreamSession
{
public:
    struct PendingWrite
    {
        shared_const_buffer buffer;
        WriteHandler handler;
    };

    StalledStreamSession(const boost::asio::any_io_executor& executor, const ServerSettings& settings, StreamMessageReceiver* receiver)
        : StreamSession(executor, settings, receiver)
    {
    }

    std::string getIP() override
    {
        return "test";
    }

    void start() override
    {
    }

    void stop() override
    {
    }

    std::deque<PendingWrite> pendingWrites;

protected:
    void sendAsync(const shared_const_buffer& buffer, WriteHandler&& handler) override
    {
        pendingWrites.push_back(PendingWrite{buffer, std::move(handler)});
    }
};

void startFirstWrite(boost::asio::io_context& ioContext, StalledStreamSession& session)
{
    ioContext.restart();
    ioContext.poll();
    REQUIRE(session.pendingWrites.size() == 1);
}

void enqueue(boost::asio::io_context& ioContext, StalledStreamSession& session, msg::message_ptr message)
{
    session.send(std::move(message));
    ioContext.restart();
    ioContext.poll();
}

uint16_t serializedMessageId(const shared_const_buffer& buffer)
{
    std::vector<char> serialized(boost::asio::buffer_size(buffer));
    boost::asio::buffer_copy(boost::asio::buffer(serialized), buffer);
    msg::BaseMessage header;
    header.deserialize(serialized.data());
    return header.id;
}

void drainWrites(boost::asio::io_context& ioContext, StalledStreamSession& session, std::vector<uint16_t>& deliveredIds)
{
    while (!session.pendingWrites.empty())
    {
        auto write = std::move(session.pendingWrites.front());
        session.pendingWrites.pop_front();
        REQUIRE(write.handler);
        deliveredIds.push_back(serializedMessageId(write.buffer));
        write.handler({}, 0);
        ioContext.restart();
        ioContext.poll();
    }
}
} // namespace

TEST_CASE("Stream session bounds queued messages while a write is stalled")
{
    boost::asio::io_context ioContext;
    ServerSettings settings;
    settings.stream.bufferMs = 200;
    NullStreamMessageReceiver receiver;
    auto session = std::make_shared<StalledStreamSession>(ioContext.get_executor(), settings, &receiver);

    auto active = std::make_shared<msg::CodecHeader>("pcm", 0);
    active->id = 42;
    session->send(active);
    startFirstWrite(ioContext, *session);

    constexpr size_t queuedMessages = 4096;
    for (size_t i = 0; i < queuedMessages; ++i)
    {
        auto message = std::make_shared<msg::Time>();
        message->id = static_cast<uint16_t>(100 + i);
        enqueue(ioContext, *session, message);
    }

    auto newest = std::make_shared<msg::Error>(500, "newest", "must survive overwrite");
    newest->id = static_cast<uint16_t>(100 + queuedMessages);
    enqueue(ioContext, *session, newest);

    std::vector<uint16_t> deliveredIds;
    drainWrites(ioContext, *session, deliveredIds);

    REQUIRE(deliveredIds.size() >= 2);
    CHECK(deliveredIds.size() < queuedMessages);
    CHECK(deliveredIds.front() == 42);
    CHECK(deliveredIds[1] > 101);
    CHECK(deliveredIds.back() == static_cast<uint16_t>(100 + queuedMessages));
    for (size_t i = 2; i < deliveredIds.size(); ++i)
        CHECK(deliveredIds[i] == deliveredIds[i - 1] + 1);
}

TEST_CASE("Stream session drops expired PCM chunks from the bounded queue")
{
    boost::asio::io_context ioContext;
    ServerSettings settings;
    settings.stream.bufferMs = 200;
    NullStreamMessageReceiver receiver;
    auto session = std::make_shared<StalledStreamSession>(ioContext.get_executor(), settings, &receiver);

    session->send(std::make_shared<msg::CodecHeader>("pcm", 0));
    startFirstWrite(ioContext, *session);

    timeval current = {};
    chronos::steadytimeofday(&current);
    const SampleFormat format(48000, 24, 1);

    auto stale = std::make_shared<msg::PcmChunk>(format, 20);
    stale->id = 1;
    stale->timestamp = tv(current.tv_sec - 2, current.tv_usec);
    enqueue(ioContext, *session, stale);

    auto fresh = std::make_shared<msg::PcmChunk>(format, 20);
    fresh->id = 2;
    fresh->timestamp = tv(current);
    enqueue(ioContext, *session, fresh);

    std::vector<uint16_t> deliveredIds;
    drainWrites(ioContext, *session, deliveredIds);

    REQUIRE(deliveredIds.size() == 2);
    CHECK(deliveredIds[0] == 0);
    CHECK(deliveredIds[1] == 2);
}
