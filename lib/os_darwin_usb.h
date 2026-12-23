/*
 * os_darwin_usb.h
 *
 * Raw USB SCSI transport for the Darwin smartmontools backend.
 *
 * Copyright (C) 2026 PeratX <peratx@itxtech.org>
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef SMARTMON_OS_DARWIN_USB_H
#define SMARTMON_OS_DARWIN_USB_H

#include <cstdint>
#include <string>
#include <vector>

#include <smartmon/dev_interface.h>

namespace smartmon {

namespace os_darwin {

struct darwin_usb_handle;

enum class darwin_usb_protocol
{
  none,
  bot,
  uasp
};

struct darwin_usb_device_info
{
  std::string device_name;
  uint64_t registry_id = 0;
  uint16_t vendor_id = 0;
  uint16_t product_id = 0;
  uint16_t device_version = 0;
  uint8_t interface_number = 0;
  darwin_usb_protocol protocol = darwin_usb_protocol::none;
};

// Return true for the explicit usbraw: selector namespace.
bool darwin_usb_is_explicit_name(const char * selector);

// Return true for whole-disk names (diskN, /dev/diskN, /dev/rdiskN) and for
// the explicit usbraw: selector namespace.
bool darwin_usb_is_device_name(const char * selector);

// Read USB identity and mass-storage protocol information without capturing
// the device.  Only one storage interface with one whole disk on a verified
// LUN 0 is supported.  Ambiguous or composite devices are excluded.
bool darwin_usb_get_device_info(const char * selector,
  darwin_usb_device_info & info, int & error_number,
  std::string & error_message);
bool darwin_usb_scan_devices(std::vector<darwin_usb_device_info> & devices,
  int & error_number, std::string & error_message);

// Resolve a whole-disk name or explicit usbraw selector, capture the complete
// USB device, and locate its active SCSI mass-storage interface.
// Fails with EBUSY if any volume on the device is mounted.
darwin_usb_handle * darwin_usb_open(const char * selector, int & error_number,
  std::string & error_message);

// Release the captured device and let macOS match its normal drivers again.
void darwin_usb_close(darwin_usb_handle * handle);

// Stable diagnostic name for the active wire protocol.
const char * darwin_usb_transport_name(const darwin_usb_handle * handle);

// Execute one allowlisted SCSI command through BOT or UASP at queue depth 1.
// The allowlist is limited to read commands plus NVMe device self-tests.
bool darwin_usb_scsi_pass_through(darwin_usb_handle * handle,
  scsi_cmnd_io * iop, int & error_number, std::string & error_message);

} // namespace os_darwin
} // namespace smartmon

#endif // SMARTMON_OS_DARWIN_USB_H
