//
//  USBSmartDevice.cpp
//
//  Every command this driver can send to a drive is listed here, and nowhere else:
//
//      ATA command              opcode / feature   data
//      IDENTIFY DEVICE          ECh                512 bytes in
//      SMART READ DATA          B0h / D0h          512 bytes in
//      SMART READ THRESHOLDS    B0h / D1h          512 bytes in
//      SMART READ LOG           B0h / D5h          512 bytes in (one sector of one log)
//      SMART RETURN STATUS      B0h / DAh          none
//      SMART EXECUTE OFF-LINE   B0h / D4h          none (start or abort a background self-test)
//
//  Each is wrapped in SCSI ATA PASS-THROUGH (16), opcode 85h, built by Apple's helpers in
//  SCSIPeripheralsDriverKit. IsAllowedCDB then checks the finished command byte by byte and
//  nothing is sent unless it passes. Do not add a command that writes to the drive, changes a
//  setting or touches firmware: drives read with this tool may hold the only copy of someone's
//  data. The self-test command is limited to the background short, extended and conveyance
//  tests and abort; they read the surface and write no user data. Captive tests are refused.
//
//  One bridge family holds an NVMe drive instead: JMicron's USB-to-NVMe bridges (JMS583). For a
//  disk matched by a personality that says so, the list is these two NVMe admin commands, both
//  reads, and the ATA commands above are refused:
//
//      NVMe admin command       opcode   arguments               data
//      Identify Controller      06h      CNS 1                   4096 bytes in
//      Get Log Page             02h      SMART / Health (02h)    512 bytes in
//
//  The bridge takes an NVMe command as three SCSI transfers, each a 12-byte CDB with opcode A1h
//  (the framing smartmontools calls sntjmicron): 512 bytes out holding the NVMe command, the
//  command's data in, then 512 bytes in holding the bridge's reply. IsAllowedNVMePayload checks
//  the command word by word and IsAllowedJMicronCDB checks each CDB before it is sent. A1h is
//  ATA PASS-THROUGH (12) to a SATA bridge, where these bytes would ask for an ATA hardware
//  reset, which is why the NVMe commands are refused unless the personality names the bridge.
//
//  Normal disk I/O does not pass through this file. The kernel half of the class
//  (IOUserSCSIPeripheralDeviceType00) is Apple's ordinary disk driver and handles it alone.
//

#include <os/log.h>

#include <DriverKit/DriverKit.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IOUserClient.h>
#include <DriverKit/OSCollections.h>

#include "USBSmartDevice.h"

#define Log(fmt, ...) os_log(OS_LOG_DEFAULT, "USBSmart: " fmt, ##__VA_ARGS__)

// ATA PASS-THROUGH (16) layout (SAT-5, 12.2.2.3).
enum
{
    kCDBOpcode          = 0,    // 85h
    kCDBProtocol        = 1,    // bits 4:1 protocol, bit 0 extend
    kCDBFlags           = 2,    // bit 5 ck_cond, bit 3 t_dir (1 = from the drive), ...
    kCDBFeatures        = 4,
    kCDBCount           = 6,
    kCDBLBALow          = 8,
    kCDBLBAMid          = 10,
    kCDBLBAHigh         = 12,
    kCDBCommand         = 14,
};

enum
{
    kATAPassThrough16       = 0x85,
    kProtocolNonData        = 3,
    kProtocolPIODataIn      = 4,
    kProtocolASM1352R0      = 0xD,  // reserved values the ASM1352R reads as "member drive 1"
    kProtocolASM1352R1      = 0xE,  // and "member drive 2" (smartmontools scsiata.cpp)
    kTDirFromDevice         = 0x08,

    kATAIdentifyDevice      = 0xEC,
    kATASmart               = 0xB0,
    kSmartReadData          = 0xD0,
    kSmartReadThresholds    = 0xD1,
    kSmartExecuteOffline    = 0xD4,
    kSmartReadLog           = 0xD5,
    kSmartReturnStatus      = 0xDA,
    kSmartLBAMid            = 0x4F,
    kSmartLBAHigh           = 0xC2,
};

// JMicron NVMe framing (smartmontools scsinvme.cpp, sntjmicron_device::nvme_pass_through).
enum
{
    kJMicronOpcode          = 0xA1,
    kJMicronCommandOut      = 0x80, // admin command, NVMe command payload follows
    kJMicronDataIn          = 0x82, // admin command, data from the drive
    kJMicronReplyIn         = 0x8F, // admin command, the bridge's reply
    kJMicronPayloadSize     = 512,
    kJMicronSignature       = 0x454D564E,   // "NVME" as a little-endian word

    kNVMeIdentify           = 0x06,
    kNVMeGetLogPage         = 0x02,
    kNVMeIdentifyController = 0x00000001,   // CDW10: CNS 1
    kNVMeSmartLog512        = 0x007F0002,   // CDW10: 128 dwords of log 02h
    kNVMeAllNamespaces      = 0xFFFFFFFF,
    kNVMeIdentifySize       = 4096,

    kTaskComplete           = 2,    // kSCSIServiceResponse_TASK_COMPLETE
    kTaskGood               = 0,    // kSCSITaskStatus_GOOD
};

struct USBSmartDevice_IVars
{
    uint32_t commandsSent;
    bool     nvmeBridge;    // the matched personality names a JMicron NVMe bridge
    IOLock * nvmeLock;      // keeps one NVMe command's three transfers together
};

bool
USBSmartDevice::init()
{
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(USBSmartDevice_IVars, 1);
    if (ivars == nullptr) {
        return false;
    }
    ivars->nvmeLock = IOLockAlloc();
    return ivars->nvmeLock != nullptr;
}

void
USBSmartDevice::free()
{
    if (ivars != nullptr && ivars->nvmeLock != nullptr) {
        IOLockFree(ivars->nvmeLock);
    }
    IOSafeDeleteNULL(ivars, USBSmartDevice_IVars, 1);
    super::free();
}

kern_return_t
IMPL(USBSmartDevice, Start)
{
    // The kernel half does all the disk bring-up. Nothing is sent to the drive from here.
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret == kIOReturnSuccess) {
        // Which command set this bridge speaks comes from the personality that matched it.
        OSDictionary * properties = nullptr;
        if (CopyProperties(&properties) == kIOReturnSuccess && properties != nullptr) {
            OSString * bridge = OSDynamicCast(OSString, properties->getObject(kUSBSmartBridgeKey));
            ivars->nvmeBridge = bridge != nullptr &&
                                strcmp(bridge->getCStringNoCopy(), kUSBSmartBridgeJMicronNVMe) == 0;
        }
        OSSafeReleaseNULL(properties);
    }
    Log("Start -> 0x%x, %{public}s bridge", ret, ivars->nvmeBridge ? "JMicron NVMe" : "SAT");
    return ret;
}

kern_return_t
IMPL(USBSmartDevice, Stop)
{
    Log("Stop");
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t
IMPL(USBSmartDevice, UserDetermineDeviceCharacteristics)
{
    // Keep every I/O limit at the kernel's defaults, so the disk behaves as it does under
    // Apple's own driver.
    *result = true;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(USBSmartDevice, NewUserClient)
{
    IOService * client = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess || client == nullptr) {
        return ret != kIOReturnSuccess ? ret : kIOReturnError;
    }
    *userClient = OSDynamicCast(IOUserClient, client);
    if (*userClient == nullptr) {
        client->release();
        return kIOReturnError;
    }
    return kIOReturnSuccess;
}

// The last check before a command leaves the driver. `cdb` is what will be sent; `command` and
// `argument` are what was asked for. Returns true only for the ATA commands in the table at the
// top of this file.
static bool
IsAllowedSelfTest(uint32_t argument)
{
    return argument == kUSBSmartSelfTestShort || argument == kUSBSmartSelfTestExtended ||
           argument == kUSBSmartSelfTestConveyance || argument == kUSBSmartSelfTestAbort;
}

// The four one-sector reads, the only commands that may name a member drive.
static bool
IsMemberRead(uint32_t command)
{
    return command == kUSBSmartIdentify || command == kUSBSmartReadData ||
           command == kUSBSmartReadThresholds || command == kUSBSmartReadLog;
}

// The protocol value a read must carry: PIO data-in for the disk the host sees, or the
// ASM1352R's reserved member selector (see USBSmartSlot).
static uint8_t
ReadProtocolFor(uint32_t slot)
{
    switch (slot) {
        case kUSBSmartSlotASM1352R0:    return kProtocolASM1352R0;
        case kUSBSmartSlotASM1352R1:    return kProtocolASM1352R1;
        default:                        return kProtocolPIODataIn;
    }
}

static bool
IsAllowedCDB(const uint8_t * cdb, uint32_t command, uint32_t argument, uint32_t slot)
{
    if (cdb[kCDBOpcode] != kATAPassThrough16) {
        return false;
    }
    if (slot != kUSBSmartSlotDefault && !IsMemberRead(command)) {
        return false;
    }
    const uint8_t protocol = (cdb[kCDBProtocol] >> 1) & 0x0F;
    const bool    fromDevice = (cdb[kCDBFlags] & kTDirFromDevice) != 0;
    const uint8_t ata = cdb[kCDBCommand];
    const uint8_t feature = cdb[kCDBFeatures];

    if (command == kUSBSmartReturnStatus) {
        return protocol == kProtocolNonData && ata == kATASmart && feature == kSmartReturnStatus &&
               cdb[kCDBLBAMid] == kSmartLBAMid && cdb[kCDBLBAHigh] == kSmartLBAHigh;
    }

    if (command == kUSBSmartSelfTest) {
        return IsAllowedSelfTest(argument) && protocol == kProtocolNonData && ata == kATASmart &&
               feature == kSmartExecuteOffline && cdb[kCDBLBALow] == (uint8_t) argument &&
               cdb[kCDBLBALow - 1] == 0 && cdb[kCDBFeatures - 1] == 0 &&
               cdb[kCDBLBAMid] == kSmartLBAMid && cdb[kCDBLBAHigh] == kSmartLBAHigh;
    }

    // Everything else reads exactly one 512-byte sector from the drive.
    if (protocol != ReadProtocolFor(slot) || !fromDevice || cdb[kCDBCount] != 1 || cdb[kCDBCount - 1] != 0) {
        return false;
    }
    if (command == kUSBSmartIdentify) {
        return ata == kATAIdentifyDevice;
    }
    if (ata != kATASmart || cdb[kCDBLBAMid] != kSmartLBAMid || cdb[kCDBLBAHigh] != kSmartLBAHigh) {
        return false;
    }
    switch (command) {
        case kUSBSmartReadData:         return feature == kSmartReadData;
        case kUSBSmartReadThresholds:   return feature == kSmartReadThresholds;
        case kUSBSmartReadLog:          return feature == kSmartReadLog && cdb[kCDBLBALow] == (uint8_t) argument;
        default:                        return false;
    }
}

static uint32_t
Word(const uint8_t * bytes, unsigned index)
{
    const uint8_t * p = bytes + index * 4;
    return (uint32_t) p[0] | (uint32_t) p[1] << 8 | (uint32_t) p[2] << 16 | (uint32_t) p[3] << 24;
}

static void
SetWord(uint8_t * bytes, unsigned index, uint32_t value)
{
    uint8_t * p = bytes + index * 4;
    p[0] = (uint8_t) value;
    p[1] = (uint8_t) (value >> 8);
    p[2] = (uint8_t) (value >> 16);
    p[3] = (uint8_t) (value >> 24);
}

// The 512 bytes sent to the bridge as an NVMe command. Only two exact commands pass: Identify
// Controller and Get Log Page for 512 bytes of the SMART / Health log. Every other word,
// including the rest of CDW0 and CDW11-15, must be zero.
static bool
IsAllowedNVMePayload(const uint8_t * payload, uint32_t command)
{
    uint32_t opcode, nsid, cdw10;
    switch (command) {
        case kUSBSmartNVMeIdentify:
            opcode = kNVMeIdentify; nsid = 0; cdw10 = kNVMeIdentifyController;
            break;
        case kUSBSmartNVMeSmartLog:
            opcode = kNVMeGetLogPage; nsid = kNVMeAllNamespaces; cdw10 = kNVMeSmartLog512;
            break;
        default:
            return false;
    }
    for (unsigned index = 0; index < kJMicronPayloadSize / 4; index++) {
        uint32_t expected = 0;
        switch (index) {
            case 0:     expected = kJMicronSignature; break;
            case 2:     expected = opcode; break;
            case 3:     expected = nsid; break;
            case 12:    expected = cdw10; break;
            default:    break;
        }
        if (Word(payload, index) != expected) {
            return false;
        }
    }
    return true;
}

// One of the three transfers: A1h, the phase, zero, a 24-bit big-endian length, zeros.
static bool
IsAllowedJMicronCDB(const uint8_t * cdb, uint8_t phase, uint32_t length)
{
    if (phase != kJMicronCommandOut && phase != kJMicronDataIn && phase != kJMicronReplyIn) {
        return false;
    }
    if (phase != kJMicronDataIn && length != kJMicronPayloadSize) {
        return false;
    }
    if (length != kJMicronPayloadSize && length != kNVMeIdentifySize) {
        return false;
    }
    if (cdb[0] != kJMicronOpcode || cdb[1] != phase || cdb[2] != 0 ||
        cdb[3] != (uint8_t) (length >> 16) || cdb[4] != (uint8_t) (length >> 8) || cdb[5] != (uint8_t) length) {
        return false;
    }
    for (unsigned index = 6; index < 16; index++) {
        if (cdb[index] != 0) {
            return false;
        }
    }
    return true;
}

kern_return_t
USBSmartDevice::RunNVMeCommand(uint32_t command, USBSmartReply * reply)
{
    const uint32_t dataSize = command == kUSBSmartNVMeIdentify ? kNVMeIdentifySize : kJMicronPayloadSize;
    uint8_t * payload = IONewZero(uint8_t, kJMicronPayloadSize);
    uint8_t * data = IONewZero(uint8_t, kNVMeIdentifySize);
    uint8_t * answer = IONewZero(uint8_t, kJMicronPayloadSize);
    uint8_t * sense = IONewZero(uint8_t, kUSBSmartSenseSize);
    kern_return_t result = kIOReturnSuccess;
    if (payload == nullptr || data == nullptr || answer == nullptr || sense == nullptr) {
        result = kIOReturnNoMemory;
    } else {
        SetWord(payload, 0, kJMicronSignature);
        SetWord(payload, 2, command == kUSBSmartNVMeIdentify ? kNVMeIdentify : kNVMeGetLogPage);
        SetWord(payload, 3, command == kUSBSmartNVMeIdentify ? 0 : kNVMeAllNamespaces);
        SetWord(payload, 12, command == kUSBSmartNVMeIdentify ? kNVMeIdentifyController : kNVMeSmartLog512);

        struct Transfer { uint8_t phase; uint8_t * buffer; uint32_t length; bool out; };
        const Transfer transfers[3] = {
            { kJMicronCommandOut, payload, kJMicronPayloadSize, true },
            { kJMicronDataIn, data, dataSize, false },
            { kJMicronReplyIn, answer, kJMicronPayloadSize, false },
        };
        bool complete = IsAllowedNVMePayload(payload, command);
        if (!complete) {
            reply->refused = 1;
        }
        uint64_t dataBytes = 0;
        uint64_t answerBytes = 0;

        // Another client's command between two of these transfers would get this one's data.
        IOLockLock(ivars->nvmeLock);
        for (unsigned index = 0; complete && index < 3; index++) {
            const Transfer & transfer = transfers[index];
            SCSIType00OutParameters request = {};
            SCSIType00InParameters  response = {};
            // Apple's helper fills in the buffer, sense, timeout and logical unit fields the way
            // UserSendCDB wants them for a 512-byte read. The command and direction are replaced.
            memset(sense, 0, kUSBSmartSenseSize);
            if (!SMART_Read_Data(&request, kUSBSmartDataSize, (UInt64) (uintptr_t) transfer.buffer,
                                 &response, (UInt64) (uintptr_t) sense)) {
                result = kIOReturnUnsupported;
                break;
            }
            memset(request.fCommandDescriptorBlock, 0, sizeof(request.fCommandDescriptorBlock));
            request.fCommandDescriptorBlock[0] = kJMicronOpcode;
            request.fCommandDescriptorBlock[1] = transfer.phase;
            request.fCommandDescriptorBlock[3] = (uint8_t) (transfer.length >> 16);
            request.fCommandDescriptorBlock[4] = (uint8_t) (transfer.length >> 8);
            request.fCommandDescriptorBlock[5] = (uint8_t) transfer.length;
            request.fRequestedByteCountOfTransfer = transfer.length;
            if (transfer.out) {
                request.fDataTransferDirection = kSCSIDataTransfer_FromInitiatorToTarget;
                request.fBufferDirection = kIOMemoryDirectionOut;
            }

            reply->nvmePhase = (uint8_t) (index + 1);
            memcpy(reply->cdb, request.fCommandDescriptorBlock, sizeof(reply->cdb));
            reply->senseLength = request.fSenseLengthRequested;
            if (!IsAllowedJMicronCDB(reply->cdb, transfer.phase, transfer.length) ||
                request.fSenseLengthRequested > kUSBSmartSenseSize) {
                reply->refused = 1;
                complete = false;
                break;
            }
            reply->sendResult = UserSendCDB(request, &response);
            ivars->commandsSent += 1;
            reply->taskStatus = (uint32_t) response.fCompletionStatus;
            reply->serviceResponse = (uint32_t) response.fServiceResponse;
            reply->realizedBytes = response.fRealizedByteCountOfTransfer;
            reply->senseValid = response.fSenseDataValid ? 1 : 0;
            memcpy(reply->sense, sense, kUSBSmartSenseSize);
            if (index == 1) {
                dataBytes = response.fRealizedByteCountOfTransfer;
            } else if (index == 2) {
                answerBytes = response.fRealizedByteCountOfTransfer;
            }
            complete = reply->sendResult == kIOReturnSuccess && reply->serviceResponse == kTaskComplete &&
                       reply->taskStatus == kTaskGood;
        }
        IOLockUnlock(ivars->nvmeLock);

        if (reply->refused) {
            Log("refused NVMe command %u at transfer %u", command, reply->nvmePhase);
        } else if (result == kIOReturnSuccess && complete) {
            // All three transfers went through. The data counts only if the bridge's reply
            // arrived whole (a short one would leave the status word at its zeroed "success"),
            // carries its signature, and the drive reported success.
            reply->realizedBytes = dataBytes;
            if (answerBytes == kJMicronPayloadSize && Word(answer, 0) == kJMicronSignature) {
                const uint32_t status = Word(answer, 5) >> 17;
                reply->nvmeReplyValid = 1;
                reply->nvmeStatus[0] = (uint8_t) status;
                reply->nvmeStatus[1] = (uint8_t) (status >> 8);
                if (status == 0) {
                    memcpy(reply->data, data, kUSBSmartDataSize);
                }
            }
        }
    }
    IOSafeDeleteNULL(payload, uint8_t, kJMicronPayloadSize);
    IOSafeDeleteNULL(data, uint8_t, kNVMeIdentifySize);
    IOSafeDeleteNULL(answer, uint8_t, kJMicronPayloadSize);
    IOSafeDeleteNULL(sense, uint8_t, kUSBSmartSenseSize);
    return result;
}

kern_return_t
USBSmartDevice::RunCommand(uint32_t command, uint32_t argument, USBSmartReply * reply)
{
    if (reply == nullptr) {
        return kIOReturnBadArgument;
    }
    memset(reply, 0, sizeof(*reply));
    reply->version = kUSBSmartReplyVersion;
    if (command == kUSBSmartNVMeIdentify || command == kUSBSmartNVMeSmartLog) {
        // No slot, no argument, and only on a bridge the personality names.
        if (argument != 0) {
            return kIOReturnBadArgument;
        }
        return ivars->nvmeBridge ? RunNVMeCommand(command, reply) : kIOReturnUnsupported;
    }
    if (ivars->nvmeBridge) {
        // An NVMe drive has no ATA commands to answer.
        return kIOReturnUnsupported;
    }
    // Split off the member slot (bits 8-15). Any other high bit, an unknown slot, or a slot on a
    // command that isn't one of the four reads is refused before anything is built.
    const uint32_t slot = (command >> kUSBSmartSlotShift) & 0xFFu;
    if ((command >> 16) != 0 || slot > kUSBSmartSlotASM1352R1) {
        return kIOReturnBadArgument;
    }
    command &= kUSBSmartCommandMask;
    if (slot != kUSBSmartSlotDefault && !IsMemberRead(command)) {
        return kIOReturnBadArgument;
    }
    if (command == kUSBSmartReadLog && argument > 0xFF) {
        return kIOReturnBadArgument;
    }
    if (command == kUSBSmartSelfTest && !IsAllowedSelfTest(argument)) {
        return kIOReturnBadArgument;
    }

    uint8_t * data = IONewZero(uint8_t, kUSBSmartDataSize);
    uint8_t * sense = IONewZero(uint8_t, kUSBSmartSenseSize);
    if (data == nullptr || sense == nullptr) {
        IOSafeDeleteNULL(data, uint8_t, kUSBSmartDataSize);
        IOSafeDeleteNULL(sense, uint8_t, kUSBSmartSenseSize);
        return kIOReturnNoMemory;
    }

    SCSIType00OutParameters request = {};
    SCSIType00InParameters  response = {};
    const UInt64 dataAddress = (UInt64) (uintptr_t) data;
    const UInt64 senseAddress = (UInt64) (uintptr_t) sense;

    bool built = false;
    switch (command) {
        case kUSBSmartIdentify:
            built = SMART_Get_Identify_Data(&request, dataAddress, &response, senseAddress);
            break;
        case kUSBSmartReadData:
            built = SMART_Read_Data(&request, kUSBSmartDataSize, dataAddress, &response, senseAddress);
            break;
        case kUSBSmartReadThresholds:
            built = SMART_Read_Data_Thresholds(&request, kUSBSmartDataSize, dataAddress, &response, senseAddress);
            break;
        case kUSBSmartReturnStatus:
            built = SMART_Return_Status(&request, &response, senseAddress);
            break;
        case kUSBSmartReadLog:
            built = SMART_Read_Log_At_Address(&request, dataAddress, 1, (UInt8) argument, &response, senseAddress);
            break;
        case kUSBSmartSelfTest:
            // Same non-data wire form as SMART RETURN STATUS, which every supported bridge is
            // known to pass: only the feature and the subcommand in LBA low differ.
            built = SMART_Return_Status(&request, &response, senseAddress);
            if (built) {
                request.fCommandDescriptorBlock[kCDBFeatures] = kSmartExecuteOffline;
                request.fCommandDescriptorBlock[kCDBLBALow] = (uint8_t) argument;
            }
            break;
        default:
            break;
    }

    kern_return_t result = kIOReturnSuccess;
    if (!built) {
        result = kIOReturnUnsupported;
    } else {
        if (command != kUSBSmartReturnStatus && command != kUSBSmartSelfTest) {
            // Every data command here reads one 512-byte sector. Apple's IDENTIFY helper leaves
            // the ATA sector count at 0 (seen on DriverKit 27.0: 85 08 0e 00 00 00 00 ... ec 00),
            // which with t_length = "count field" asks the bridge for no data at all. Send the
            // form smartmontools has used with every SAT bridge for years: count 1.
            if (request.fCommandDescriptorBlock[kCDBCount] == 0) {
                request.fCommandDescriptorBlock[kCDBCount] = 1;
            }
            request.fRequestedByteCountOfTransfer = kUSBSmartDataSize;
            if (slot != kUSBSmartSlotDefault) {
                // Name the member drive: replace protocol bits 4:1, keep the extend bit.
                uint8_t & byte1 = request.fCommandDescriptorBlock[kCDBProtocol];
                byte1 = (uint8_t) ((ReadProtocolFor(slot) << 1) | (byte1 & 0x01));
            }
        }
        memcpy(reply->cdb, request.fCommandDescriptorBlock, sizeof(reply->cdb));
        reply->senseLength = request.fSenseLengthRequested;
        if (!IsAllowedCDB(reply->cdb, command, argument, slot) ||
            request.fSenseLengthRequested > kUSBSmartSenseSize ||
            request.fRequestedByteCountOfTransfer > kUSBSmartDataSize) {
            // Report the command back instead of sending it, so the mismatch can be diagnosed.
            reply->refused = 1;
            Log("refused command %u: opcode %02x ata %02x feature %02x", command,
                reply->cdb[kCDBOpcode], reply->cdb[kCDBCommand], reply->cdb[kCDBFeatures]);
        } else {
            reply->sendResult = UserSendCDB(request, &response);
            ivars->commandsSent += 1;
            reply->taskStatus = (uint32_t) response.fCompletionStatus;
            reply->serviceResponse = (uint32_t) response.fServiceResponse;
            reply->realizedBytes = response.fRealizedByteCountOfTransfer;
            reply->senseValid = response.fSenseDataValid ? 1 : 0;
            memcpy(reply->sense, sense, kUSBSmartSenseSize);
            memcpy(reply->data, data, kUSBSmartDataSize);
        }
    }

    IOSafeDeleteNULL(data, uint8_t, kUSBSmartDataSize);
    IOSafeDeleteNULL(sense, uint8_t, kUSBSmartSenseSize);
    return result;
}
