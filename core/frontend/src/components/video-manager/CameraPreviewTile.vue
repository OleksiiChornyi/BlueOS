<template>
  <div class="camera-tile">
    <canvas
      v-show="mode === 'live' && has_image"
      ref="canvas"
      class="camera-image"
    />
    <img
      v-if="mode === 'thumbnail' && thumbnail_url"
      :src="thumbnail_url"
      class="camera-image"
      alt=""
    >
    <span class="camera-label">
      {{ label }}
    </span>
    <div
      v-if="!has_image"
      class="camera-placeholder text-center"
    >
      {{ placeholder }}
    </div>
    <div
      v-if="show_codec_warning"
      class="camera-warning"
      :style="{ backgroundColor: warning_color }"
    >
      {{ t`H265 may not decode in this browser` }}
    </div>
  </div>
</template>

<script lang="ts">
import type { Sample, Subscriber } from '@eclipse-zenoh/zenoh-ts'
import { parse as parseMessageDefinition } from '@foxglove/rosmsg'
import { MessageReader } from '@foxglove/rosmsg2-serialization'
import axios from 'axios'
import { t } from 'ttag'
import Vue, { PropType } from 'vue'

import zenoh from '@/libs/zenoh'
import { OneMoreTime } from '@/one-more-time'
import video from '@/store/video'
import { UGV_RUST } from '@/style/colors/ugv'
import { StreamStatus, VideoEncodeTypeEnum } from '@/types/video'

// Without a decoded image for this long the stream is reported as unavailable and the preview restarts
const FRAME_TIMEOUT_MS = 8000

interface CompressedVideo {
  data: Uint8Array
  format: string
}

let reader_promise: Promise<MessageReader> | undefined

function compressedVideoReader(): Promise<MessageReader> {
  reader_promise ??= axios.get('/msgs/CompressedVideo.msg')
    .then((response) => new MessageReader(parseMessageDefinition(response.data as string)))
    .catch((error) => {
      reader_promise = undefined
      throw error
    })
  return reader_promise
}

function nalUnits(data: Uint8Array): Uint8Array[] {
  const units: Uint8Array[] = []
  let start = -1
  for (let i = 0; i + 2 < data.length; i += 1) {
    if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1) {
      if (start >= 0) {
        units.push(data.subarray(start, i))
      }
      start = i + 3
      i += 2
    }
  }
  if (start >= 0 && start < data.length) {
    units.push(data.subarray(start))
  }
  return units
}

function isKeyFrame(units: Uint8Array[], format: string): boolean {
  if (format === 'h265') {
    return units.some((unit) => {
      const type = unit[0] >> 1 & 0x3f
      return type >= 16 && type <= 21
    })
  }
  return units.some((unit) => (unit[0] & 0x1f) === 5)
}

function hex(value: number): string {
  return value.toString(16).padStart(2, '0')
}

function decoderCodec(units: Uint8Array[], format: string): string {
  if (format === 'h265') {
    // Main profile, level 3.1: the decoder reads the real parameters from the in-band VPS/SPS
    return 'hev1.1.6.L93.B0'
  }
  const sps = units.find((unit) => (unit[0] & 0x1f) === 7)
  if (!sps || sps.length < 4) {
    return 'avc1.42E01E'
  }
  return `avc1.${hex(sps[1])}${hex(sps[2])}${hex(sps[3])}`
}

export default Vue.extend({
  name: 'CameraPreviewTile',
  props: {
    stream: {
      type: Object as PropType<StreamStatus>,
      required: true,
    },
  },
  data() {
    return {
      mode: 'live' as 'live' | 'thumbnail',
      has_image: false,
      timed_out: false,
      thumbnail_url: undefined as string | undefined,
      last_image_time: 0,
      subscriber: null as Subscriber | null,
      decoder: null as VideoDecoder | null,
      configuring_decoder: false,
      waiting_key_frame: true,
      decoder_failed: false,
      // Async work started before a restart or destroy checks this to drop its result
      generation: 0,
      warning_color: UGV_RUST,
      watchdog: new OneMoreTime({ delay: 1000, disposeWith: this, autostart: true }),
    }
  },
  computed: {
    name(): string {
      return this.stream.video_and_stream.name
    },
    encode(): string | undefined {
      const { encode } = this.stream.video_and_stream.stream_information.configuration
      if (encode === undefined) {
        return undefined
      }
      return typeof encode === 'string' ? encode : encode.UNKNOWN
    },
    label(): string {
      return this.encode ? `${this.name} (${this.encode})` : this.name
    },
    placeholder(): string {
      if (this.timed_out) {
        return t`${this.name} unavailable, retrying...`
      }
      return t`Connecting to ${this.name}...`
    },
    show_codec_warning(): boolean {
      return this.encode === VideoEncodeTypeEnum.H265 && !this.has_image
    },
    topic(): string {
      return `video/${this.name.replace(/[^a-zA-Z0-9]/g, '')}/stream`
    },
    thumbnail_source(): string | undefined {
      const source = this.stream.video_and_stream.video_source
      if ('Local' in source) {
        return source.Local.device_path
      }
      if ('Redirect' in source) {
        return source.Redirect.source.Redirect
      }
      if ('Onvif' in source) {
        return source.Onvif.source.Onvif
      }
      if ('Gst' in source) {
        return source.Gst.source.Fake
      }
      return undefined
    },
    live_supported(): boolean {
      // WebCodecs only exists in secure contexts, plain http vehicles fall back to thumbnails
      const zenoh_disabled = this.stream.video_and_stream.stream_information.extended_configuration?.disable_zenoh
      return 'VideoDecoder' in window && !zenoh_disabled
    },
  },
  mounted() {
    this.watchdog.setAction(this.checkFrames)
    this.start()
  },
  beforeDestroy() {
    this.generation += 1
    this.stop()
  },
  methods: {
    start(): void {
      this.generation += 1
      this.last_image_time = Date.now()
      if (this.live_supported && !this.decoder_failed) {
        this.mode = 'live'
        this.startLive()
        return
      }
      this.mode = 'thumbnail'
      if (this.thumbnail_source) {
        video.startGetThumbnailForDevice(this.thumbnail_source)
      }
    },
    stop(): void {
      this.subscriber?.undeclare()
      this.subscriber = null
      this.closeDecoder()
      if (this.thumbnail_source) {
        video.stopGetThumbnailForDevice(this.thumbnail_source)
      }
    },
    async startLive(): Promise<void> {
      const { generation } = this
      try {
        const reader = await compressedVideoReader()
        const subscriber = await zenoh.subscriber(this.topic, async (sample: Sample) => {
          this.handleSample(reader.readMessage(sample.payload().toBytes()) as CompressedVideo)
        })
        if (generation !== this.generation) {
          subscriber?.undeclare()
          return
        }
        this.subscriber = subscriber
      } catch (error) {
        console.warn(`Live preview of ${this.name} is not available:`, error)
        this.decoder_failed = true
      }
    },
    handleSample(message: CompressedVideo): void {
      const units = nalUnits(message.data)
      const key = isKeyFrame(units, message.format)
      if (!this.decoder) {
        // The key frame carries the parameter sets the codec string is built from
        if (key && !this.configuring_decoder) {
          this.openDecoder(decoderCodec(units, message.format))
        }
        return
      }
      if (this.decoder.state !== 'configured') {
        return
      }
      // A decoder rejects delta frames until it got a key frame after configure()
      if (this.waiting_key_frame && !key) {
        return
      }
      this.waiting_key_frame = false
      this.decoder.decode(new EncodedVideoChunk({
        type: key ? 'key' : 'delta',
        timestamp: performance.now() * 1000,
        data: message.data,
      }))
    },
    async openDecoder(codec: string): Promise<void> {
      const { generation } = this
      this.configuring_decoder = true
      try {
        const support = await VideoDecoder.isConfigSupported({ codec, optimizeForLatency: true })
        if (generation !== this.generation) {
          return
        }
        if (!support.supported) {
          console.warn(`This browser cannot decode ${codec}, using thumbnails for ${this.name}`)
          this.decoder_failed = true
          this.stop()
          this.start()
          return
        }
        const decoder = new VideoDecoder({
          output: (frame: VideoFrame) => {
            this.drawFrame(frame)
            frame.close()
          },
          error: (error: Error) => {
            console.warn(`Live preview of ${this.name} failed to decode:`, error)
            this.closeDecoder()
          },
        })
        decoder.configure({ codec, optimizeForLatency: true })
        this.decoder = decoder
        this.waiting_key_frame = true
      } catch (error) {
        console.warn(`Could not start the live preview decoder of ${this.name}:`, error)
        this.decoder_failed = true
      } finally {
        this.configuring_decoder = false
      }
    },
    closeDecoder(): void {
      if (this.decoder && this.decoder.state !== 'closed') {
        this.decoder.close()
      }
      this.decoder = null
    },
    drawFrame(frame: VideoFrame): void {
      const canvas = this.$refs.canvas as HTMLCanvasElement | undefined
      const context = canvas?.getContext('2d')
      if (!canvas || !context) {
        return
      }
      canvas.width = frame.displayWidth
      canvas.height = frame.displayHeight
      context.drawImage(frame, 0, 0)
      this.markImage()
    },
    markImage(): void {
      this.has_image = true
      this.timed_out = false
      this.last_image_time = Date.now()
    },
    checkFrames(): void {
      if (this.mode === 'thumbnail' && this.thumbnail_source) {
        const thumbnail = video.thumbnails.get(this.thumbnail_source)
        if (thumbnail?.status === 200 && thumbnail.source && thumbnail.source !== this.thumbnail_url) {
          this.thumbnail_url = thumbnail.source
          this.markImage()
        }
      }
      if (Date.now() - this.last_image_time < FRAME_TIMEOUT_MS) {
        return
      }
      this.has_image = false
      this.timed_out = true
      this.thumbnail_url = undefined
      this.stop()
      this.start()
    },
  },
})
</script>

<style scoped>
.camera-tile {
  position: relative;
  border: 2px dashed rgba(255, 255, 255, 0.3);
  border-radius: 4px;
  overflow: hidden;
  min-height: 0;
  height: 100%;
  display: flex;
  align-items: center;
  justify-content: center;
}

.camera-image {
  width: 100%;
  height: 100%;
  object-fit: contain;
}

.camera-label {
  position: absolute;
  top: 6px;
  left: 6px;
  padding: 2px 8px;
  border-radius: 4px;
  background: rgba(0, 0, 0, 0.75);
  color: white;
  font-size: 13px;
}

.camera-placeholder {
  position: absolute;
  padding: 0 24px;
  opacity: 0.35;
}

.camera-warning {
  position: absolute;
  left: 4px;
  right: 0;
  bottom: 0;
  padding: 4px 8px;
  border-radius: 4px;
  color: white;
  font-size: 13px;
}
</style>
