/*
 * farmcmds.cpp
 *
 * Home page of code is: https://www.smartmontools.org
 *
 * Copyright (C) 2021 - 2023 Seagate Technology LLC and/or its Affiliates
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "config.h"

#define __STDC_FORMAT_MACROS 1
#include <inttypes.h>

#include <smartmon/farmcmds.h>

#include <smartmon/atacmds.h>
#include <smartmon/knowndrives.h>
#include <smartmon/scsicmds.h>

#include <errno.h>
#include <stddef.h>

namespace smartmon {
SMARTMON_BEGIN_VERSION_NAMESPACE

/////////////////////////////////////////////////////////////////////////////////////////
// Seagate ATA Field Access Reliability Metrics (FARM) log (Log 0xA6)

/*
 *  Determines whether the current drive is an ATA Seagate drive
 *
 *  @param  drive:  Pointer to drive struct containing ATA device information (*ata_identify_device)
 *  @param  dbentry:  Pointer to struct containing drive database entries (see drivedb.h) (drive_settings*)
 *  @return True if the drive is a Seagate drive, false otherwise (bool)
 */
bool ataIsSeagate(const ata_identify_device& drive, const drive_settings* dbentry) {
  if (dbentry && str_starts_with(dbentry->modelfamily, "Seagate")) {
    return true;
  }
  char model[40 + 1];
  format_char_array(model, drive.model);
  if (regular_expression("^ST[0-9]{3,5}[A-Z]{2}[A-Z0-9]{3,5}(-.*)?$").full_match(model)) {
    return true;
  }
  return false;
}


/*
 *  Reads vendor-specific FARM log (GP Log 0xA6) data from Seagate
 *  drives and parses data into FARM log structures
 *  Returns parsed structure as defined in atacmds.h
 *
 *  @param  device:   Pointer to instantiated device object (ata_device*)
 *  @param  farmLog:  Reference to parsed data in structure(s) with named members (ataFarmLog&)
 *  @param  nsectors: Number of 512-byte sectors in this log (unsigned int)
 *  @return true if read successful, false otherwise (bool)
 */
bool ataReadFarmLog(ata_device* device, ataFarmLog& farmLog, unsigned nsectors) {
  // Set up constants for FARM log
  const size_t FARM_PAGE_SIZE = 16384;
  const size_t FARM_ATTRIBUTE_SIZE = 8;
  const size_t FARM_MAX_PAGES = 6;
  const size_t FARM_SECTOR_SIZE = FARM_PAGE_SIZE * FARM_MAX_PAGES / nsectors;
  const unsigned FARM_SECTORS_PER_PAGE = nsectors / FARM_MAX_PAGES;
  const size_t FARM_CURRENT_PAGE_DATA_SIZE[FARM_MAX_PAGES] = {
    sizeof(ataFarmHeader),
    sizeof(ataFarmDriveInformation),
    sizeof(ataFarmWorkloadStatistics),
    sizeof(ataFarmErrorStatistics),
    sizeof(ataFarmEnvironmentStatistics),
    sizeof(ataFarmReliabilityStatistics) };
  farmLog = { };
  unsigned numSectorsToRead = (sizeof(ataFarmHeader) / FARM_SECTOR_SIZE) + 1;
  // Go through each of the six pages of the FARM log
  for (unsigned page = 0; page < FARM_MAX_PAGES; page++) {
    // Reset the buffer
    uint8_t pageBuffer[FARM_PAGE_SIZE] = { };
    // Reset the current FARM log page
    uint64_t currentFarmLogPage[FARM_PAGE_SIZE / FARM_ATTRIBUTE_SIZE] = { };
    // Read the desired quantity of sectors from the current page into the buffer
    bool readSuccessful = ata_read_log_ext(device, 0xA6, 0, page * FARM_SECTORS_PER_PAGE, pageBuffer, numSectorsToRead);
    if (!readSuccessful)
      return device->set_err(EIO, "Read FARM Log page %u: %s", page, device->get_errmsg());
    // Read the page from the buffer, one attribute (8 bytes) at a time
    for (unsigned pageOffset = 0; pageOffset < FARM_CURRENT_PAGE_DATA_SIZE[page]; pageOffset += FARM_ATTRIBUTE_SIZE) {
      uint64_t currentMetric = 0;
      // Read each attribute from the buffer, one byte at a time (combine 8 bytes, little endian)
      for (unsigned byteOffset = 0; byteOffset < FARM_ATTRIBUTE_SIZE - 1; byteOffset++) {
        currentMetric |= (uint64_t)(pageBuffer[pageOffset + byteOffset] |
                                        (pageBuffer[pageOffset + byteOffset + 1] << 8)) << (byteOffset * 8);
      }
      // Check the status bit and strip it off if necessary
      if (currentMetric >> 56 == 0xC0) {
        currentMetric &= 0x00FFFFFFFFFFFFFFULL;
      } else {
        currentMetric = 0;
      }
      // Page 0 is the log header, so check the log signature to verify this is a FARM log
      if (page == 0 && pageOffset == 0) {
        if (currentMetric != 0x00004641524D4552)
          return device->set_err(EIO, "FARM log header is invalid (log signature=0x%" PRIx64 ")", currentMetric);
      }
      // Store value in structure for access to log by metric name
      currentFarmLogPage[pageOffset / FARM_ATTRIBUTE_SIZE] = currentMetric;
    }
    // Copies array values to struct for named member access
    // Check number of sectors to read for next page
    switch (page) {
      case 0:
        memcpy(&farmLog.header, currentFarmLogPage, sizeof(farmLog.header));
        numSectorsToRead = (sizeof(ataFarmDriveInformation) / FARM_SECTOR_SIZE) + 1;
        break;
      case 1:
        memcpy(&farmLog.driveInformation, currentFarmLogPage, sizeof(farmLog.driveInformation));
        numSectorsToRead = (sizeof(ataFarmWorkloadStatistics) / FARM_SECTOR_SIZE) + 1;
        break;
      case 2:
        memcpy(&farmLog.workload, currentFarmLogPage, sizeof(farmLog.workload));
        numSectorsToRead = (sizeof(ataFarmErrorStatistics) / FARM_SECTOR_SIZE) + 1;
        break;
      case 3:
        memcpy(&farmLog.error, currentFarmLogPage, sizeof(farmLog.error));
        numSectorsToRead = (sizeof(ataFarmEnvironmentStatistics) / FARM_SECTOR_SIZE) + 1;
        break;
      case 4:
        memcpy(&farmLog.environment, currentFarmLogPage, sizeof(farmLog.environment));
        numSectorsToRead = (sizeof(ataFarmReliabilityStatistics) / FARM_SECTOR_SIZE) + 1;
        break;
      case 5:
        memcpy(&farmLog.reliability, currentFarmLogPage, sizeof(farmLog.reliability));
        break;
    }
  }
  return true;
}

/////////////////////////////////////////////////////////////////////////////////////////
// Seagate SCSI Field Access Reliability Metrics (FARM) log (Log page 0x3D, sub-page 0x3)


/*
 *  Determines whether the current drive is a SCSI Seagate drive
 *
 *  @param  scsi_vendor:  Text of SCSI vendor field (char*)
 *  @return True if the drive is a Seagate drive, false otherwise (bool)
 */
bool scsiIsSeagate(char* scsi_vendor) {
  return (0 == memcmp(scsi_vendor, "SEAGATE", strlen("SEAGATE")));
}

namespace {

// Return the offset and size of the scsiFarmLog member for a FARM
// parameter code, or false if the code is not defined.  Unknown codes
// must be skipped: the previous offset computation saturated at
// sizeof(scsiFarmLog) for them and the copies then wrote out of bounds.
bool scsiFarmParameterDest(unsigned code, size_t& offset, size_t& size)
{
  struct dest { unsigned code; size_t offset; size_t size; };
  static const dest dests[] = {
    {0x00, offsetof(scsiFarmLog, header), sizeof(scsiFarmHeader)},
    {0x01, offsetof(scsiFarmLog, driveInformation), sizeof(scsiFarmDriveInformation)},
    {0x02, offsetof(scsiFarmLog, workload), sizeof(scsiFarmWorkloadStatistics)},
    {0x03, offsetof(scsiFarmLog, error), sizeof(scsiFarmErrorStatistics)},
    {0x04, offsetof(scsiFarmLog, environment), sizeof(scsiFarmEnvironmentStatistics)},
    {0x05, offsetof(scsiFarmLog, reliability), sizeof(scsiFarmReliabilityStatistics)},
    {0x06, offsetof(scsiFarmLog, driveInformation2), sizeof(scsiFarmDriveInformation2)},
    {0x07, offsetof(scsiFarmLog, environment2), sizeof(scsiFarmEnvironmentStatistics2)},
    {0x50, offsetof(scsiFarmLog, actuator0), sizeof(scsiFarmByActuator)},
    {0x51, offsetof(scsiFarmLog, actuatorFLED0), sizeof(scsiFarmByActuatorFLED)},
    {0x52, offsetof(scsiFarmLog, actuatorReallocation0), sizeof(scsiFarmByActuatorReallocation)},
    {0x60, offsetof(scsiFarmLog, actuator1), sizeof(scsiFarmByActuator)},
    {0x61, offsetof(scsiFarmLog, actuatorFLED1), sizeof(scsiFarmByActuatorFLED)},
    {0x62, offsetof(scsiFarmLog, actuatorReallocation1), sizeof(scsiFarmByActuatorReallocation)},
    {0x70, offsetof(scsiFarmLog, actuator2), sizeof(scsiFarmByActuator)},
    {0x71, offsetof(scsiFarmLog, actuatorFLED2), sizeof(scsiFarmByActuatorFLED)},
    {0x72, offsetof(scsiFarmLog, actuatorReallocation2), sizeof(scsiFarmByActuatorReallocation)},
    {0x80, offsetof(scsiFarmLog, actuator3), sizeof(scsiFarmByActuator)},
    {0x81, offsetof(scsiFarmLog, actuatorFLED3), sizeof(scsiFarmByActuatorFLED)},
    {0x82, offsetof(scsiFarmLog, actuatorReallocation3), sizeof(scsiFarmByActuatorReallocation)},
  };
  for (const dest& d : dests) {
    if (d.code == code) {
      offset = d.offset; size = d.size;
      return true;
    }
  }
  // "By Head" parameters are consecutive members; the defined code
  // ranges map onto them without gaps.
  unsigned index;
  if (0x10 <= code && code <= 0x29)
    index = code - 0x10;
  else if (0x30 <= code && code <= 0x35)
    index = (0x2a - 0x10) + (code - 0x30);
  else if (0x40 <= code && code <= 0x4e)
    index = (0x2a - 0x10) + (0x36 - 0x30) + (code - 0x40);
  else
    return false;
  offset = offsetof(scsiFarmLog, reserved) + index * sizeof(scsiFarmByHead);
  size = sizeof(scsiFarmByHead);
  return true;
}

} // namespace

/*
 *  Reads vendor-specific FARM log (SCSI log page 0x3D, sub-page 0x3) data from Seagate
 *  drives and parses data into FARM log structures
 *  Returns parsed structure as defined in scsicmds.h
 *
 *  @param  device: Pointer to instantiated device object (scsi_device*)
 *  @param  farmLog:  Reference to parsed data in structure(s) with named members (scsiFarmLog&)
 *  @return true if read successful, false otherwise (bool)
 */
bool scsiReadFarmLog(scsi_device* device, scsiFarmLog& farmLog) {
  const uint32_t LOG_RESP_LONG_LEN = ((62 * 256) + 252);
  const size_t FARM_ATTRIBUTE_SIZE = 8;
  uint8_t gBuf[LOG_RESP_LONG_LEN] = { };
  farmLog = { };
  if (0 != scsiLogSense(device, SEAGATE_FARM_LPAGE, SEAGATE_FARM_CURRENT_L_SPAGE, gBuf, LOG_RESP_LONG_LEN, 0))
    return false;
  // Log page header
  farmLog.pageHeader.pageCode = gBuf[0];
  farmLog.pageHeader.subpageCode = gBuf[1];
  farmLog.pageHeader.pageLength = gBuf[2] << 8 | gBuf[3];
  // PAGE LENGTH counts the parameter bytes after the page header.
  // Clamp a declared page that does not fit in the response buffer
  // to the buffer, as in Seagate's fix, instead of discarding the
  // whole log. scsiLogSense() does not report the transfer length,
  // so the buffer size is the bound for a clamped page.
    const bool pageTruncated = farmLog.pageHeader.pageLength
                           > LOG_RESP_LONG_LEN - sizeof(scsiFarmPageHeader);
  const size_t pageEnd = (pageTruncated ? LOG_RESP_LONG_LEN
    : sizeof(scsiFarmPageHeader) + farmLog.pageHeader.pageLength);
  bool firstParameter = true;
  size_t pageOffset = sizeof(scsiFarmPageHeader);
  for (; pageOffset + sizeof(scsiFarmParameterHeader) <= pageEnd; ) {
    scsiFarmParameterHeader parameterHeader;
    parameterHeader.parameterCode = (gBuf[pageOffset] << 8) | gBuf[pageOffset + 1];
    parameterHeader.parameterControl = gBuf[pageOffset + 2];
    parameterHeader.parameterLength = gBuf[pageOffset + 3];
    const size_t parameterEnd = pageOffset + sizeof(scsiFarmParameterHeader)
                              + parameterHeader.parameterLength;
    const bool parameterTruncated = parameterEnd > pageEnd;
    // On a clamped page, keep the complete metrics that fit.
    const size_t availableLength = (parameterTruncated ? pageEnd : parameterEnd)
      - pageOffset - sizeof(scsiFarmParameterHeader);
    if (parameterTruncated && !pageTruncated)
                           return device->set_err(EIO, "FARM log parameter 0x%04x is truncated", parameterHeader.parameterCode);
    if (firstParameter && (parameterHeader.parameterCode != 0
                           || availableLength < FARM_ATTRIBUTE_SIZE))
      return device->set_err(EIO, "FARM log header is missing");
    // Parameter 0 is the validated log header.  A later duplicate must
    // not overwrite it.
    if (!firstParameter && parameterHeader.parameterCode == 0)
      return device->set_err(EIO, "FARM log header is duplicated");
    size_t destOffset, destSize;
    if (scsiFarmParameterDest(parameterHeader.parameterCode, destOffset, destSize)) {
      // Never copy more than the destination member can hold, however
      // large a length the device declares.
      size_t copyLength = availableLength;
      if (copyLength > destSize - sizeof(scsiFarmParameterHeader))
        copyLength = destSize - sizeof(scsiFarmParameterHeader);
      char* dest = reinterpret_cast<char*>(&farmLog) + destOffset;
      memcpy(dest, &parameterHeader, sizeof(scsiFarmParameterHeader));
      for (size_t i = 0; i + FARM_ATTRIBUTE_SIZE <= copyLength; i += FARM_ATTRIBUTE_SIZE) {
        uint64_t currentMetric = 0;
        // Read each attribute from the buffer, one byte at a time (combine 8 bytes, big endian)
        for (unsigned byteOffset = 0; byteOffset < FARM_ATTRIBUTE_SIZE; byteOffset++)
          currentMetric |= (uint64_t)(gBuf[pageOffset + sizeof(scsiFarmParameterHeader) + i + byteOffset])
                           << ((7 - byteOffset) * 8);
        // Check the status bit and strip it off if necessary
        if (currentMetric >> 56 == 0xC0)
          currentMetric &= 0x00FFFFFFFFFFFFFFULL;
        else
          currentMetric = 0;
        // Parameter 0 is the log header, so check the log signature to
        // verify this is a FARM log
        if (firstParameter && parameterHeader.parameterCode == 0 && i == 0
            && currentMetric != 0x00004641524D4552)
          return device->set_err(EIO, "FARM log header is invalid (log signature=0x%" PRIx64 ")",
                                 currentMetric);
        memcpy(dest + sizeof(scsiFarmParameterHeader) + i, &currentMetric,
               sizeof(currentMetric));
      }
    }
    // Unknown parameter codes are skipped, not stored.
    firstParameter = false;
    pageOffset = parameterEnd;
  }
  // PAGE LENGTH covers log parameters only, so anything left over
  // cannot form a complete parameter header: unless the page was
  // clamped to the buffer, it is malformed or transferred short.
  if (!pageTruncated && pageOffset != pageEnd)
    return device->set_err(EIO, "FARM log page has %u trailing bytes",
                           (unsigned)(pageEnd - pageOffset));
  if (firstParameter)
    return device->set_err(EIO, "FARM log page is empty");
  return true;
}

SMARTMON_END_VERSION_NAMESPACE
} // namespace smartmon
