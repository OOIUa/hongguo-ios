// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import MediaToolbox

/// Install once before queueing. The tap travels with the item across preview, full screen and PiP.
enum PlaybackAudioMix {
    @MainActor static func install(on item: AVPlayerItem) async {
        guard item.audioMix == nil, !Task.isCancelled,
              let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
              !tracks.isEmpty, !Task.isCancelled, item.audioMix == nil else { return }

        var inputs = [AVMutableAudioMixInputParameters]()
        for track in tracks {
            guard let tap = makeTap() else { return }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.audioTapProcessor = tap
            inputs.append(input)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = inputs
        item.audioMix = mix
    }

    private static func makeTap() -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: nil,
            init: { _, _, storage in
                let state = UnsafeMutablePointer<TapState>.allocate(capacity: 1)
                state.initialize(to: TapState())
                storage.pointee = UnsafeMutableRawPointer(state)
            },
            finalize: { tap in
                let state = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: TapState.self)
                state.deinitialize(count: 1)
                state.deallocate()
            },
            prepare: { tap, _, format in
                let state = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: TapState.self)
                state.pointee = TapState(format: format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, flags, buffers, framesOut, flagsOut in
                framesOut.pointee = 0
                flagsOut.pointee = 0
                let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut)
                guard status == noErr else { framesOut.pointee = 0; return }
                let state = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: TapState.self)
                if (flags | flagsOut.pointee) & kMTAudioProcessingTapFlag_StartOfStream != 0 {
                    state.pointee.loudness.reset()
                }
                state.pointee.process(buffers, frames: framesOut.pointee)
            }
        )
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr
        else { return nil }
        return tap
    }
}

// The tap owns all state. Its real-time callback processes the supplied memory in place.
private struct TapState {
    var loudness: PlaybackLoudness
    private let channels: Int
    private let planar: Bool
    private let bytesPerFrame: Int
    private let floatingPoint: Bool

    init(format: AudioStreamBasicDescription = AudioStreamBasicDescription()) {
        let flags = format.mFormatFlags
        let isFloat = flags & kAudioFormatFlagIsFloat != 0
        floatingPoint = isFloat
        channels = Int(format.mChannelsPerFrame)
        planar = flags & kAudioFormatFlagIsNonInterleaved != 0 && channels == 2
        loudness = PlaybackLoudness(sampleRate: format.mSampleRate)
        let sampleBytes = isFloat ? 4 : 2
        let stride = sampleBytes * (planar ? 1 : channels)
        guard format.mFormatID == kAudioFormatLinearPCM, channels == 1 || channels == 2,
              flags & kAudioFormatFlagIsBigEndian == 0,
              isFloat || flags & kAudioFormatFlagIsSignedInteger != 0,
              format.mBitsPerChannel == sampleBytes * 8, format.mBytesPerFrame == stride else {
            bytesPerFrame = 0
            return
        }
        bytesPerFrame = stride
    }

    mutating func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard frames > 0, bytesPerFrame > 0 else { return }
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        guard list.count == (planar ? 2 : 1) else { return }
        for index in 0..<list.count {
            let buffer = list[index]
            guard buffer.mNumberChannels == (planar ? 1 : channels),
                  frames <= Int(buffer.mDataByteSize) / bytesPerFrame, buffer.mData != nil else { return }
        }
        guard let samples = list[0].mData else { return }
        let right = planar ? list[1].mData : nil
        if floatingPoint {
            loudness.process(samples.assumingMemoryBound(to: Float.self), frames: frames, channels: channels,
                             right: right?.assumingMemoryBound(to: Float.self))
        } else {
            loudness.process(samples.assumingMemoryBound(to: Int16.self), frames: frames, channels: channels,
                             right: right?.assumingMemoryBound(to: Int16.self))
        }
    }
}
