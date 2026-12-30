import Testing
import CUVCFrame

@Suite("CUVCFrame")
struct CUVCFrameTests {
    private func append(
        _ assembler: inout FCUVCFrameAssembler,
        flags: UInt8,
        data: [UInt8],
        dest: inout [UInt8],
        expected: Int,
        pts: UInt32? = nil,
        scr: UInt32? = nil,
        sof: UInt16? = nil,
        meta: inout FCUVCFrameMetadata
    ) -> Bool {
        var headerLen: UInt8 = 2
        if pts != nil { headerLen += 4 }
        if scr != nil { headerLen += 6 }
        var payload = [UInt8]()
        payload.reserveCapacity(Int(headerLen) + data.count)
        payload.append(headerLen)
        var actualFlags = flags
        if pts != nil { actualFlags |= 0x04 }
        if scr != nil { actualFlags |= 0x08 }
        payload.append(actualFlags)
        if let pts {
            payload.append(UInt8(pts & 0xff))
            payload.append(UInt8((pts >> 8) & 0xff))
            payload.append(UInt8((pts >> 16) & 0xff))
            payload.append(UInt8((pts >> 24) & 0xff))
        }
        if let scr {
            let s = sof ?? 0
            payload.append(UInt8(scr & 0xff))
            payload.append(UInt8((scr >> 8) & 0xff))
            payload.append(UInt8((scr >> 16) & 0xff))
            payload.append(UInt8((scr >> 24) & 0xff))
            payload.append(UInt8(s & 0xff))
            payload.append(UInt8((s >> 8) & 0x07))
        }
        payload.append(contentsOf: data)
        return payload.withUnsafeBufferPointer { pBuf in
            dest.withUnsafeMutableBufferPointer { dBuf in
                fc_uvc_assembler_append(&assembler, pBuf.baseAddress, pBuf.count, dBuf.baseAddress, expected, &meta)
            }
        }
    }

    @Test func skipsInitialMidFrameUntilEOF() {
        var asm = FCUVCFrameAssembler()
        var meta = FCUVCFrameMetadata()
        var dest = [UInt8](repeating: 0, count: 4)

        #expect(!append(&asm, flags: 0x00, data: [9, 9], dest: &dest, expected: 4, meta: &meta))
        #expect(!append(&asm, flags: 0x02, data: [8, 8], dest: &dest, expected: 4, meta: &meta))
        #expect(asm.synchronized)

        #expect(!append(&asm, flags: 0x01, data: [1, 2], dest: &dest, expected: 4, pts: 0x12345678, scr: 0x01020304, sof: 0x555, meta: &meta))
        #expect(append(&asm, flags: 0x03, data: [3, 4], dest: &dest, expected: 4, meta: &meta))
        #expect(dest == [1, 2, 3, 4])
        #expect(meta.has_pts)
        #expect(meta.pts == 0x12345678)
        #expect(meta.has_scr)
        #expect(meta.scr == 0x01020304)
        #expect(meta.sof == 0x555)
        #expect(meta.fid == 1)
        #expect(asm.completed_frames == 1)
    }

    @Test func errorBitDiscardsFrame() {
        var asm = FCUVCFrameAssembler()
        var meta = FCUVCFrameMetadata()
        var dest = [UInt8](repeating: 0, count: 2)

        _ = append(&asm, flags: 0x02, data: [0], dest: &dest, expected: 2, meta: &meta)
        #expect(!append(&asm, flags: 0x01, data: [7], dest: &dest, expected: 2, meta: &meta))
        #expect(!append(&asm, flags: 0x43, data: [8], dest: &dest, expected: 2, meta: &meta))
        #expect(asm.error_packets == 1)
        #expect(asm.rejected_frames == 1)
        #expect(asm.completed_frames == 0)
    }

    @Test func sizeMismatchDiscardsFrame() {
        var asm = FCUVCFrameAssembler()
        var meta = FCUVCFrameMetadata()
        var dest = [UInt8](repeating: 0, count: 3)

        _ = append(&asm, flags: 0x02, data: [0], dest: &dest, expected: 3, meta: &meta)
        #expect(!append(&asm, flags: 0x01, data: [1, 2], dest: &dest, expected: 3, meta: &meta))
        #expect(!append(&asm, flags: 0x03, data: [3, 4], dest: &dest, expected: 3, meta: &meta))
        #expect(asm.rejected_frames == 1)
    }

    @Test func invalidHeaderLengthResetsSync() {
        var asm = FCUVCFrameAssembler()
        var meta = FCUVCFrameMetadata()
        var dest = [UInt8](repeating: 0, count: 4)
        let bad: [UInt8] = [5, 0x04, 1, 2, 3]
        #expect(!fc_uvc_assembler_append(&asm, bad, bad.count, &dest, dest.count, &meta))
        #expect(!asm.synchronized)
        #expect(asm.invalid_headers == 1)
    }

    @Test func toneMapReports() {
        var off = [UInt8](repeating: 0xFF, count: Int(FC_ELGATO_HID_OUTPUT_BYTES))
        var on = [UInt8](repeating: 0xFF, count: Int(FC_ELGATO_HID_OUTPUT_BYTES))
        fc_elgato_build_tonemap_report(&off, false)
        fc_elgato_build_tonemap_report(&on, true)
        #expect(Array(off.prefix(7)) == [0x06, 0x06, 0x06, 0x55, 0x02, 0x0a, 0x00])
        #expect(Array(on.prefix(7)) == [0x06, 0x06, 0x06, 0x55, 0x02, 0x0a, 0x01])
        #expect(off.dropFirst(7).allSatisfy { $0 == 0 })
    }

    @Test func parseRealHD60XPQInfoFrame() {
        var report = [UInt8](repeating: 0, count: 33)
        report[0] = 0x00
        report[1] = 0x87
        report[2] = 0x01
        report[3] = 0x1a
        report[4] = 0x5c
        report[5] = 0x02
        report[6] = 0x00
        report[32] = 0x01

        var info = FCHDMIHDRInfoFrame()
        #expect(fc_elgato_parse_hdr_infoframe(report, report.count, &info))
        #expect(info.valid)
        #expect(info.checksum_ok)
        #expect(info.report_prefix == 0x00)
        #expect(info.eotf == UInt8(FC_HDMI_EOTF_PQ.rawValue))
        #expect(info.metadata_id == 0)
        #expect(!info.has_mastering_metadata)
        #expect(!info.has_cll)
    }

    @Test func parseInfoFrameWithPrefix05AndType1Metadata() {
        var report = [UInt8](repeating: 0, count: 33)
        report[0] = 0x05
        report[1] = 0x87
        report[2] = 0x01
        report[3] = 0x1a
        report[5] = 0x02
        report[23] = 0xe8
        report[24] = 0x03
        report[25] = 50
        report[27] = 0x58
        report[28] = 0x02
        report[29] = 0x90
        report[30] = 0x01
        var sum: UInt8 = 0
        for i in 1...30 { sum &+= report[i] }
        report[4] = 0 &- sum

        var info = FCHDMIHDRInfoFrame()
        #expect(fc_elgato_parse_hdr_infoframe(report, report.count, &info))
        #expect(info.has_mastering_metadata)
        #expect(info.max_display_luminance_nits == 1000)
        #expect(abs(info.min_display_luminance_nits - 0.005) < 0.0001)
        #expect(info.has_cll)
        #expect(info.max_cll_nits == 600)
        #expect(info.max_fall_nits == 400)
    }

    @Test func rejectsBadChecksumInfoFrame() {
        var report = [UInt8](repeating: 0, count: 33)
        report[0] = 0x00
        report[1] = 0x87
        report[2] = 0x01
        report[3] = 0x1a
        report[4] = 0x5d
        report[5] = 0x02
        var info = FCHDMIHDRInfoFrame()
        #expect(!fc_elgato_parse_hdr_infoframe(report, report.count, &info))
        #expect(fc_elgato_classify_hdr_report(report, report.count, &info) == FC_HDMI_INFOFRAME_INVALID)
        #expect(!info.valid)
    }

    @Test func classifyHDRReportDistinguishesValidPQSDRAndAbsentSDR() {
        var info = FCHDMIHDRInfoFrame()

        // 1. All-zero packet with prefix 0x00 -> ABSENT_SDR
        var absent00 = [UInt8](repeating: 0, count: 33)
        absent00[0] = 0x00
        #expect(fc_elgato_classify_hdr_report(absent00, absent00.count, &info) == FC_HDMI_INFOFRAME_ABSENT_SDR)
        #expect(!info.valid)
        #expect(info.eotf == UInt8(FC_HDMI_EOTF_SDR.rawValue))

        // 2. All-zero packet with prefix 0x05 -> ABSENT_SDR
        var absent05 = [UInt8](repeating: 0, count: 33)
        absent05[0] = 0x05
        #expect(fc_elgato_classify_hdr_report(absent05, absent05.count, &info) == FC_HDMI_INFOFRAME_ABSENT_SDR)
        #expect(!info.valid)
        #expect(info.eotf == UInt8(FC_HDMI_EOTF_SDR.rawValue))

        // 3. Valid CTA-861-G SDR packet (EOTF = 0)
        var sdrPacket = [UInt8](repeating: 0, count: 33)
        sdrPacket[0] = 0x00
        sdrPacket[1] = 0x87
        sdrPacket[2] = 0x01
        sdrPacket[3] = 0x1a
        sdrPacket[5] = 0x00 // EOTF = SDR
        var sum: UInt8 = 0
        for i in 1...30 { sum &+= sdrPacket[i] }
        sdrPacket[4] = 0 &- sum
        #expect(fc_elgato_classify_hdr_report(sdrPacket, sdrPacket.count, &info) == FC_HDMI_INFOFRAME_VALID)
        #expect(info.valid)
        #expect(info.eotf == UInt8(FC_HDMI_EOTF_SDR.rawValue))

        // 4. Valid PQ packet -> VALID
        var pqPacket = [UInt8](repeating: 0, count: 33)
        pqPacket[0] = 0x00
        pqPacket[1] = 0x87
        pqPacket[2] = 0x01
        pqPacket[3] = 0x1a
        pqPacket[4] = 0x5c
        pqPacket[5] = 0x02
        #expect(fc_elgato_classify_hdr_report(pqPacket, pqPacket.count, &info) == FC_HDMI_INFOFRAME_VALID)
        #expect(info.valid)
        #expect(info.eotf == UInt8(FC_HDMI_EOTF_PQ.rawValue))
    }

    @Test func parsesHD60XDescriptorsIncludingP010AndUACAudio() {
        var desc: [UInt8] = [
            0x09, 0x02, 0x00, 0x00, 0x05, 0x01, 0x00, 0x80, 0xFA,
            0x09, 0x04, 0x00, 0x00, 0x01, 0x0e, 0x01, 0x00, 0x00,
            0x0d, 0x24, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01,
            0x09, 0x04, 0x01, 0x00, 0x01, 0x0e, 0x02, 0x00, 0x00,
            0x1b, 0x24, 0x04, 0x03, 0x02,
            0x50, 0x30, 0x31, 0x30, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
            0x18, 0x01, 0x00, 0x00, 0x00, 0x00,
            0x2a, 0x24, 0x05, 0x01, 0x02, 0x80, 0x07, 0x38, 0x04,
            0x00, 0x60, 0x28, 0x4a, 0x00, 0x80, 0xfa, 0xb1, 0x00, 0xec, 0x5e, 0x00,
            0x0a, 0x8b, 0x02, 0x00, 0x04,
            0x0a, 0x8b, 0x02, 0x00,
            0x40, 0x0d, 0x03, 0x00,
            0x15, 0x16, 0x05, 0x00,
            0x80, 0x1a, 0x06, 0x00,
            0x06, 0x24, 0x0d, 0x01, 0x01, 0x01,
            0x07, 0x05, 0x83, 0x02, 0x00, 0x04, 0x00,
            0x09, 0x04, 0x02, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00,
            0x09, 0x04, 0x03, 0x00, 0x00, 0x01, 0x02, 0x00, 0x00,
            0x09, 0x04, 0x03, 0x01, 0x01, 0x01, 0x02, 0x00, 0x00,
            0x0b, 0x24, 0x02, 0x01, 0x02, 0x02, 0x10, 0x01, 0x80, 0xbb, 0x00,
            0x07, 0x05, 0x84, 0x01, 0xc0, 0x00, 0x01,
            0x09, 0x04, 0x07, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00
        ]
        let total = UInt16(desc.count)
        desc[2] = UInt8(total & 0xff)
        desc[3] = UInt8(total >> 8)

        var info = FCUSBConfigInfo()
        #expect(fc_parse_usb_config_descriptor(desc, desc.count, &info))
        #expect(info.bcd_uvc == 0x0110)
        #expect(info.has_video_streaming)
        #expect(info.video_streaming_interface == 1)
        #expect(info.video_endpoint_address == 0x83)
        #expect(info.video_endpoint_is_bulk)
        #expect(info.video_endpoint_max_packet == 1024)
        #expect(info.has_hid)
        #expect(info.hid_interface == 7)
        #expect(info.format_count == 1)

        let p010 = fc_find_uvc_format(&info, 3)
        #expect(p010 != nil)
        #expect(p010?.pointee.kind == FC_UVC_PIXFMT_P010)
        let f1080 = fc_find_uvc_frame(p010, 1)
        #expect(f1080 != nil)
        #expect(f1080?.pointee.width == 1920)
        #expect(f1080?.pointee.height == 1080)
        #expect(f1080?.pointee.interval_count == 4)
        #expect(f1080?.pointee.intervals.0 == 166666)
        #expect(f1080?.pointee.intervals.2 == 333333)
        #expect(fc_uvc_expected_frame_bytes(FC_UVC_PIXFMT_P010, 1920, 1080, 24) == 6_220_800)

        #expect(info.audio.present)
        #expect(!info.audio.is_uac2)
        #expect(info.audio.streaming_interface == 3)
        #expect(info.audio.alt_setting == 1)
        #expect(info.audio.endpoint_address == 0x84)
        #expect(info.audio.max_packet_size == 192)
        #expect(info.audio.channels == 2)
        #expect(info.audio.bit_resolution == 16)
        #expect(info.audio.sample_rates.0 == 48000)
    }
}
