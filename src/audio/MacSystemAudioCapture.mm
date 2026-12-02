#include "MacSystemAudioCapture.h"

#include <QDebug>
#include <QMetaObject>
#include <QMutexLocker>
#include <QPointer>

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>

#include <algorithm>
#include <cmath>

// This file is compiled without ARC, Objective-C objects are released manually.

namespace {

// == kAudioObjectPropertyElementMain (only declared as available since macOS 12):
const AudioObjectPropertyElement kElementMain = 0;

// maximum amount of unread data to keep (1 second), older data is dropped:
const int MAX_BUFFER_BYTES = MacSystemAudioCapture::SAMPLE_RATE * MacSystemAudioCapture::CHANNEL_COUNT * 2;

QString getStringProperty(AudioObjectID object, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kElementMain};
    CFStringRef value = nullptr;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, &value) != noErr || !value) {
        return QString();
    }
    QString result = QString::fromCFString(value);
    CFRelease(value);
    return result;
}

bool hasOutputStreams(AudioObjectID device) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &address, 0, nullptr, &size) != noErr) return false;
    return size > 0;
}

QString defaultOutputDeviceUid() {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kElementMain};
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &device) != noErr) {
        return QString();
    }
    return getStringProperty(device, kAudioDevicePropertyDeviceUID);
}

QString statusToString(OSStatus status) {
    // many Core Audio errors are four character codes:
    const UInt32 code = static_cast<UInt32>(status);
    char chars[5] = {char(code >> 24), char(code >> 16), char(code >> 8), char(code), 0};
    bool printable = std::all_of(chars, chars + 4, [](char c) { return c >= 32 && c < 127; });
    return printable ? QString("'%1' (%2)").arg(chars).arg(status) : QString::number(status);
}

}  // namespace


struct MacSystemAudioCapture::Private {
    AudioObjectID tap = kAudioObjectUnknown;
    AudioObjectID aggregateDevice = kAudioObjectUnknown;
    AudioDeviceIOProcID ioProc = nullptr;
    dispatch_queue_t queue = nullptr;
    AudioStreamBasicDescription format = {};
};


bool MacSystemAudioCapture::isSupported() {
    if (@available(macOS 14.2, *)) {
        return true;
    }
    return false;
}

QVector<MacAudioOutputDevice> MacSystemAudioCapture::availableOutputDevices() {
    QVector<MacAudioOutputDevice> result;
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, nullptr, &size) != noErr) {
        return result;
    }
    QVector<AudioObjectID> devices(int(size / sizeof(AudioObjectID)));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, devices.data()) != noErr) {
        return result;
    }
    for (AudioObjectID device: devices) {
        if (!hasOutputStreams(device)) continue;
        MacAudioOutputDevice info;
        info.uid = getStringProperty(device, kAudioDevicePropertyDeviceUID);
        info.name = getStringProperty(device, kAudioObjectPropertyName);
        if (info.uid.isEmpty() || info.name.isEmpty()) continue;
        result.append(info);
    }
    return result;
}

MacSystemAudioCapture::MacSystemAudioCapture(const QString& deviceUid, QObject* parent)
    : QIODevice(parent)
    , d(new Private())
    , m_deviceUid(deviceUid)
    , m_notifyPending(false)
    , m_inputSampleRate(SAMPLE_RATE)
    , m_resamplePosition(0.0)
    , m_lastLeft(0.0f)
    , m_lastRight(0.0f)
{
}

MacSystemAudioCapture::~MacSystemAudioCapture() {
    stop();
    delete d;
}

bool MacSystemAudioCapture::start() {
    if (d->ioProc) return true;  // already running

    if (@available(macOS 14.2, *)) @autoreleasepool {
        const QString outputUid = m_deviceUid.isEmpty() ? defaultOutputDeviceUid() : m_deviceUid;
        if (outputUid.isEmpty()) {
            setErrorString("No audio output device found.");
            return false;
        }

        // --- create the process tap:
        CATapDescription* description = nil;
        if (m_deviceUid.isEmpty()) {
            // all audio of all processes, mixed down to stereo:
            description = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
        } else {
            // all audio of all processes that is played on the given device:
            description = [[CATapDescription alloc] initExcludingProcesses:@[]
                                                              andDeviceUID:m_deviceUid.toNSString()
                                                                withStream:0];
            description.mixdown = YES;
            description.mono = NO;
        }
        description.name = @"Luminosus Sound2Light";
        description.privateTap = YES;
        description.muteBehavior = CATapUnmuted;
        NSString* tapUid = [[description.UUID UUIDString] retain];

        OSStatus status = AudioHardwareCreateProcessTap(description, &d->tap);
        [description release];
        if (status != noErr) {
            [tapUid release];
            setErrorString("Could not create audio tap: " + statusToString(status));
            stop();
            return false;
        }

        // --- read the format of the tap:
        AudioObjectPropertyAddress formatAddress = {kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal, kElementMain};
        UInt32 size = sizeof(d->format);
        status = AudioObjectGetPropertyData(d->tap, &formatAddress, 0, nullptr, &size, &d->format);
        if (status != noErr || d->format.mFormatID != kAudioFormatLinearPCM
                || !(d->format.mFormatFlags & kAudioFormatFlagIsFloat) || d->format.mBitsPerChannel != 32) {
            [tapUid release];
            setErrorString("Unsupported audio tap format: " + statusToString(status));
            stop();
            return false;
        }
        m_inputSampleRate = d->format.mSampleRate > 0 ? d->format.mSampleRate : SAMPLE_RATE;
        m_resamplePosition = 0.0;
        m_lastLeft = m_lastRight = 0.0f;

        // --- create a private aggregate device that contains the tap:
        NSString* aggregateUid = [[NSUUID UUID] UUIDString];
        NSString* outputUidNs = outputUid.toNSString();
        NSDictionary* aggregateDescription = @{
            @(kAudioAggregateDeviceNameKey): @"Luminosus Output Capture",
            @(kAudioAggregateDeviceUIDKey): aggregateUid,
            @(kAudioAggregateDeviceMainSubDeviceKey): outputUidNs,
            @(kAudioAggregateDeviceIsPrivateKey): @YES,
            @(kAudioAggregateDeviceIsStackedKey): @NO,
            @(kAudioAggregateDeviceTapAutoStartKey): @YES,
            @(kAudioAggregateDeviceSubDeviceListKey): @[
                @{ @(kAudioSubDeviceUIDKey): outputUidNs }
            ],
            @(kAudioAggregateDeviceTapListKey): @[
                @{ @(kAudioSubTapDriftCompensationKey): @YES,
                   @(kAudioSubTapUIDKey): tapUid }
            ],
        };
        status = AudioHardwareCreateAggregateDevice((CFDictionaryRef)aggregateDescription, &d->aggregateDevice);
        [tapUid release];
        if (status != noErr) {
            setErrorString("Could not create aggregate device: " + statusToString(status));
            stop();
            return false;
        }

        // --- receive audio:
        d->queue = dispatch_queue_create("org.luminosus.output-capture", DISPATCH_QUEUE_SERIAL);
        MacSystemAudioCapture* capture = this;
        status = AudioDeviceCreateIOProcIDWithBlock(&d->ioProc, d->aggregateDevice, d->queue,
            ^(const AudioTimeStamp*, const AudioBufferList* inputData, const AudioTimeStamp*,
              AudioBufferList*, const AudioTimeStamp*) {
                capture->processInput(inputData);
            });
        if (status != noErr) {
            d->ioProc = nullptr;
            setErrorString("Could not create IO proc: " + statusToString(status));
            stop();
            return false;
        }

        if (!isOpen()) open(QIODevice::ReadOnly);

        status = AudioDeviceStart(d->aggregateDevice, d->ioProc);
        if (status != noErr) {
            setErrorString("Could not start capturing: " + statusToString(status));
            stop();
            return false;
        }
        qInfo() << "Capturing audio output" << (m_deviceUid.isEmpty() ? QString("(all)") : m_deviceUid)
                << "at" << m_inputSampleRate << "Hz," << d->format.mChannelsPerFrame << "channels";
        return true;
    }

    setErrorString("Capturing audio outputs requires macOS 14.2 or later.");
    return false;
}

void MacSystemAudioCapture::stop() {
    if (d->aggregateDevice != kAudioObjectUnknown && d->ioProc) {
        AudioDeviceStop(d->aggregateDevice, d->ioProc);
        AudioDeviceDestroyIOProcID(d->aggregateDevice, d->ioProc);
    }
    d->ioProc = nullptr;
    if (d->queue) {
        // wait for a callback that may still be running:
        dispatch_sync(d->queue, ^{});
        dispatch_release(d->queue);
        d->queue = nullptr;
    }
    if (d->aggregateDevice != kAudioObjectUnknown) {
        AudioHardwareDestroyAggregateDevice(d->aggregateDevice);
        d->aggregateDevice = kAudioObjectUnknown;
    }
    if (d->tap != kAudioObjectUnknown) {
        if (@available(macOS 14.2, *)) {
            AudioHardwareDestroyProcessTap(d->tap);
        }
        d->tap = kAudioObjectUnknown;
    }
    if (isOpen()) close();
    QMutexLocker locker(&m_mutex);
    m_buffer.clear();
}

qint64 MacSystemAudioCapture::bytesAvailable() const {
    QMutexLocker locker(&m_mutex);
    return m_buffer.size() + QIODevice::bytesAvailable();
}

qint64 MacSystemAudioCapture::readData(char* data, qint64 maxSize) {
    QMutexLocker locker(&m_mutex);
    const int count = int(std::min<qint64>(maxSize, m_buffer.size()));
    if (count <= 0) return 0;
    memcpy(data, m_buffer.constData(), size_t(count));
    m_buffer.remove(0, count);
    return count;
}

void MacSystemAudioCapture::appendFrame(float left, float right, QByteArray& out) {
    const qint16 samples[2] = {
        qint16(std::lround(std::max(-1.0f, std::min(1.0f, left)) * 32767.0f)),
        qint16(std::lround(std::max(-1.0f, std::min(1.0f, right)) * 32767.0f))
    };
    out.append(reinterpret_cast<const char*>(samples), sizeof(samples));
}

void MacSystemAudioCapture::processInput(const void* bufferListPtr) {
    const AudioBufferList* bufferList = static_cast<const AudioBufferList*>(bufferListPtr);
    if (!bufferList || bufferList->mNumberBuffers == 0) return;

    const bool nonInterleaved = d->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved;
    const UInt32 channels = std::max<UInt32>(1, d->format.mChannelsPerFrame);
    const AudioBuffer& first = bufferList->mBuffers[0];
    if (!first.mData) return;

    const float* leftData = static_cast<const float*>(first.mData);
    const float* rightData = leftData;
    UInt32 stride = 1;
    UInt32 frames = 0;
    if (nonInterleaved) {
        frames = first.mDataByteSize / sizeof(float);
        if (bufferList->mNumberBuffers > 1 && bufferList->mBuffers[1].mData) {
            rightData = static_cast<const float*>(bufferList->mBuffers[1].mData);
        }
    } else {
        const UInt32 bufferChannels = std::max<UInt32>(1, first.mNumberChannels ? first.mNumberChannels : channels);
        stride = bufferChannels;
        frames = first.mDataByteSize / (sizeof(float) * bufferChannels);
        if (bufferChannels > 1) rightData = leftData + 1;
    }

    // linear resampling from the device sample rate to SAMPLE_RATE:
    const double step = m_inputSampleRate / SAMPLE_RATE;
    QByteArray out;
    out.reserve(int((frames / step + 2) * CHANNEL_COUNT * sizeof(qint16)));
    for (UInt32 i = 0; i < frames; ++i) {
        const float left = leftData[i * stride];
        const float right = rightData[i * stride];
        while (m_resamplePosition < 1.0) {
            const float t = float(m_resamplePosition);
            appendFrame(m_lastLeft + (left - m_lastLeft) * t, m_lastRight + (right - m_lastRight) * t, out);
            m_resamplePosition += step;
        }
        m_resamplePosition -= 1.0;
        m_lastLeft = left;
        m_lastRight = right;
    }
    if (out.isEmpty()) return;

    bool notify = false;
    {
        QMutexLocker locker(&m_mutex);
        m_buffer.append(out);
        if (m_buffer.size() > MAX_BUFFER_BYTES) {
            // nobody is reading fast enough, drop the oldest data (whole frames):
            const int frameBytes = CHANNEL_COUNT * int(sizeof(qint16));
            const int excess = (m_buffer.size() - MAX_BUFFER_BYTES) / frameBytes * frameBytes;
            m_buffer.remove(0, excess);
        }
        if (!m_notifyPending) {
            m_notifyPending = true;
            notify = true;
        }
    }
    if (notify) {
        // emit readyRead() in the thread of this object
        // (the call is dropped automatically if this object is destroyed before):
        QMetaObject::invokeMethod(this, [this]() {
            {
                QMutexLocker locker(&m_mutex);
                m_notifyPending = false;
            }
            emit readyRead();
        }, Qt::QueuedConnection);
    }
}
