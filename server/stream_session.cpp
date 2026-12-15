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

// prototype/interface header file
#include "stream_session.hpp"

// local headers
#include "common/aixlog.hpp"

// 3rd party headers

// standard headers
#include <iostream>


using namespace std;
using namespace streamreader;

static constexpr auto LOG_TAG = "StreamSession";


StreamSession::StreamSession(const boost::asio::any_io_executor& executor, const ServerSettings& server_settings, StreamMessageReceiver* receiver)
    : authinfo(server_settings.auth), messageReceiver_(receiver), pcm_stream_(nullptr), strand_(boost::asio::make_strand(executor))
{
    base_msg_size_ = baseMessage_.getSize();
    buffer_.resize(base_msg_size_);
}


void StreamSession::setPcmStream(PcmStreamPtr pcmStream)
{
    std::lock_guard<std::mutex> lock(mutex_);
    pcm_stream_ = std::move(pcmStream);
}


const PcmStreamPtr StreamSession::pcmStream() const
{
    std::lock_guard<std::mutex> lock(mutex_);
    return pcm_stream_;
}


void StreamSession::sendNext()
{
    if (sending_ || messageCount_ == 0)
        return;

    auto buffer = std::move(*messages_[messageHead_]);
    messages_[messageHead_].reset();
    messageHead_ = (messageHead_ + 1) % maxPendingMessages_;
    --messageCount_;
    if (messageCount_ == 0)
        messageHead_ = 0;

    sending_ = true;
    buffer.on_air = true;
    sendAsync(buffer, boost::asio::bind_executor(strand_, [this, self = shared_from_this(), buffer](boost::system::error_code ec, std::size_t length)
    {
        auto write_handler = buffer.getWriteHandler();
        if (write_handler)
            write_handler(ec, length);

        sending_ = false;
        if (ec)
        {
            clearPendingMessages();
            LOG(ERROR, LOG_TAG) << "StreamSession write error (msg length: " << length << "): " << ec.message() << "\n";
            if (messageReceiver_ != nullptr)
                messageReceiver_->onDisconnect(this);
            return;
        }
        if (messageCount_ > 0)
            sendNext();
        else
            queueOverflowLogged_ = false;
    }));
}


void StreamSession::pruneExpiredMessages()
{
    if (messageCount_ == 0)
        return;

    size_t kept = 0;
    for (size_t i = 0; i < messageCount_; ++i)
    {
        const size_t source = (messageHead_ + i) % maxPendingMessages_;
        auto& slot = messages_[source];
        if (!slot)
            continue;

        const auto& msg = slot->message();
        if (msg.is_pcm_chunk)
        {
            const auto age = chronos::clk::now() - msg.rec_time;
            if (age > std::chrono::milliseconds(bufferMs_) + 100ms)
            {
                slot.reset();
                continue;
            }
        }

        if (kept != i)
        {
            const size_t destination = (messageHead_ + kept) % maxPendingMessages_;
            messages_[destination] = std::move(slot);
            slot.reset();
        }
        ++kept;
    }

    messageCount_ = kept;
    if (messageCount_ == 0)
        messageHead_ = 0;
}


void StreamSession::clearPendingMessages()
{
    for (size_t i = 0; i < messageCount_; ++i)
        messages_[(messageHead_ + i) % maxPendingMessages_].reset();
    messageHead_ = 0;
    messageCount_ = 0;
    queueOverflowLogged_ = false;
}


void StreamSession::send(shared_const_buffer const_buf, WriteHandler&& handler)
{
    boost::asio::post(strand_, [this, self = shared_from_this(), const_buf = std::move(const_buf), handler = std::move(handler)]() mutable
    {
        pruneExpiredMessages();

        if (messageCount_ == maxPendingMessages_)
        {
            auto dropped = std::move(*messages_[messageHead_]);
            messages_[messageHead_].reset();
            messageHead_ = (messageHead_ + 1) % maxPendingMessages_;
            --messageCount_;
            if (!queueOverflowLogged_)
            {
                LOG(INFO, LOG_TAG) << "Outbound message queue full (" << maxPendingMessages_ << " messages); dropping oldest message ("
                                   << dropped.message().type << ")\n";
                queueOverflowLogged_ = true;
            }
        }

        const_buf.setWriteHandler(std::move(handler));
        const size_t tail = (messageHead_ + messageCount_) % maxPendingMessages_;
        messages_[tail] = std::move(const_buf);
        ++messageCount_;

        if (sending_)
        {
            LOG(TRACE, LOG_TAG) << "outstanding async_write\n";
            return;
        }
        sendNext();
    });
}


void StreamSession::send(const msg::message_ptr& message, WriteHandler&& handler)
{
    if (!message)
        return;

    // TODO: better set the timestamp in send_next for more accurate time sync
    send(shared_const_buffer(*message), std::move(handler));
}


void StreamSession::setBufferMs(size_t bufferMs)
{
    bufferMs_ = bufferMs;
}
