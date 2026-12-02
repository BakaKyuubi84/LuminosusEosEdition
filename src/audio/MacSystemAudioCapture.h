#ifndef MACSYSTEMAUDIOCAPTURE_H
#define MACSYSTEMAUDIOCAPTURE_H

#include <QIODevice>
#include <QMutex>
#include <QString>
#include <QVector>

/**
 * @brief The MacAudioOutputDevice struct describes an audio output device on macOS.
 */
struct MacAudioOutputDevice {
    QString uid;   //!< Core Audio device UID
    QString name;  //!< human readable name
};

/**
 * @brief The MacSystemAudioCapture class captures what macOS plays on an audio
 * output device (or on all outputs) using Core Audio process taps (macOS 14.2+).
 *
 * It behaves like the QIODevice returned by QAudioInput::start(): the captured
 * audio is provided as interleaved stereo 16 bit signed PCM at 44100 Hz and
 * readyRead() is emitted in the thread of this object when new data is available.
 *
 * The first time a capture is started macOS asks the user for permission
 * ("System Audio Recording"). If it is denied, only silence is delivered.
 */
class MacSystemAudioCapture : public QIODevice
{
    Q_OBJECT

public:
    static const int SAMPLE_RATE = 44100;
    static const int CHANNEL_COUNT = 2;

    /**
     * @brief isSupported returns true if the running macOS version supports process taps
     */
    static bool isSupported();

    /**
     * @brief availableOutputDevices returns all audio devices that have output streams
     */
    static QVector<MacAudioOutputDevice> availableOutputDevices();

    /**
     * @brief MacSystemAudioCapture creates a capture object (doesn't start it)
     * @param deviceUid UID of the output device to capture, empty for all system audio
     */
    explicit MacSystemAudioCapture(const QString& deviceUid, QObject* parent = nullptr);
    ~MacSystemAudioCapture() override;

    /**
     * @brief start creates the tap and starts capturing, see errorString() on failure
     */
    bool start();

    /**
     * @brief stop stops capturing and releases all Core Audio objects
     */
    void stop();

    bool isSequential() const override { return true; }
    qint64 bytesAvailable() const override;

protected:
    qint64 readData(char* data, qint64 maxSize) override;
    qint64 writeData(const char*, qint64) override { return -1; }

private:
    /**
     * @brief processInput is called on the Core Audio IO thread with new audio data
     * @param bufferList a pointer to an AudioBufferList
     */
    void processInput(const void* bufferList);

    void appendFrame(float left, float right, QByteArray& out);

    struct Private;
    Private* d;  //!< Core Audio handles (defined in .mm file)

    const QString m_deviceUid;

    mutable QMutex m_mutex;  //!< protects m_buffer and m_notifyPending
    QByteArray m_buffer;  //!< captured PCM data not yet read
    bool m_notifyPending;  //!< true if a readyRead() emission is already queued

    // resampler state (only used on the IO thread):
    double m_inputSampleRate;
    double m_resamplePosition;
    float m_lastLeft;
    float m_lastRight;
};

#endif // MACSYSTEMAUDIOCAPTURE_H
