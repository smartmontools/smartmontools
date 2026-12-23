/*
 * os_darwin_usb.mm
 *
 * Raw USB device capture for the Darwin smartmontools backend.
 *
 * Copyright (C) 2026 PeratX <peratx@itxtech.org>
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "config.h"

#include <algorithm>
#include <memory>
#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <set>
#include <string>
#include <type_traits>
#include <vector>

#include <unistd.h>

#include <dispatch/dispatch.h>

#import <DiskArbitration/DiskArbitration.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOBSD.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/storage/IOMedia.h>
#import <IOKit/storage/IOStorageProtocolCharacteristics.h>
#import <IOKit/usb/USBSpec.h>
#import <IOUSBHost/IOUSBHost.h>

#include <smartmon/scsicmds.h>
#include <smartmon/utility.h>
#include "os_darwin_usb.h"

namespace smartmon {
namespace os_darwin {

struct darwin_usb_handle
{
  bool uasp_requires_streams = false;
  IOUSBHostDevice * device = nil;
  IOUSBHostInterface * interface = nil;
  IOUSBHostPipe * bulk_in = nil;
  IOUSBHostPipe * bulk_out = nil;
  IOUSBHostPipe * uas_command = nil;
  IOUSBHostPipe * uas_status = nil;
  IOUSBHostPipe * uas_data_in = nil;
  IOUSBHostPipe * uas_data_out = nil;
  IOUSBHostStream * uas_status_stream = nil;
  IOUSBHostStream * uas_data_in_stream = nil;
  IOUSBHostStream * uas_data_out_stream = nil;
  bool uas_streams_enabled = false;
  bool transport_failed = false;
  darwin_usb_protocol transport = darwin_usb_protocol::none;
  uint8_t interface_number = 0;
  uint32_t next_tag = 0;
};
struct bot_result
{
  uint8_t status;
  uint32_t residue;
};

static std::string ns_error_string(NSError * error)
{
  if (!error)
    return "unknown IOUSBHost error";
  const char * text = [[error localizedDescription] UTF8String];
  const char * domain = [[error domain] UTF8String];
  const char * reason = [[error localizedFailureReason] UTF8String];
  std::string message = (text && *text ? text : "unknown IOUSBHost error");
  const bool add_reason = reason && *reason
    && message.find(reason) == std::string::npos;
  char code[40];
  snprintf(code, sizeof(code), " (0x%08x)", (unsigned)[error code]);
  message += code;
  if (domain && *domain)
    message += std::string(" [") + domain + "]";
  if (add_reason)
    message += std::string(": ") + reason;
  return message;
}

// The framework is weakly linked so normal ATA/NVMe access still works on
// systems predating IOUSBHost.  Do not resolve any of its symbols until this
// check succeeds.
static bool raw_usb_is_available()
{
  @autoreleasepool {
    return NSClassFromString(@"IOUSBHostDevice") != nil;
  }
}

static io_service_t find_usb_device_ancestor(io_service_t service)
{
  io_registry_entry_t current = service;
  IOObjectRetain(current);

  while (current) {
    if (IOObjectConformsTo(current, "IOUSBHostDevice"))
      return current;

    io_registry_entry_t parent = MACH_PORT_NULL;
    kern_return_t kr = IORegistryEntryGetParentEntry(current, kIOServicePlane,
      &parent);
    IOObjectRelease(current);
    if (kr != KERN_SUCCESS)
      return MACH_PORT_NULL;
    current = parent;
  }
  return MACH_PORT_NULL;
}


static bool is_whole_disk_name(const char * text)
{
  if (!text || strncmp(text, "disk", 4) || !text[4])
    return false;
  for (const char * p = text + 4; *p; ++p) {
    if (*p < '0' || *p > '9')
      return false;
  }
  return true;
}

static const char * strip_bsd_device_path(const char * value)
{
  if (!strncmp(value, "/dev/rdisk", 10))
    return value + 6;
  if (!strncmp(value, "/dev/disk", 9))
    return value + 5;
  return value;
}

static const char usbraw_prefix[] = "usbraw:";

bool darwin_usb_is_explicit_name(const char * selector)
{
  return selector && !strncmp(selector, usbraw_prefix, sizeof(usbraw_prefix) - 1);
}

bool darwin_usb_is_device_name(const char * selector)
{
  if (!selector)
    return false;
  if (darwin_usb_is_explicit_name(selector))
    return true;
  return is_whole_disk_name(strip_bsd_device_path(selector));
}

// Return the whole-disk BSD name (diskN) for 'diskN', '/dev/diskN',
// '/dev/rdiskN' and the same forms prefixed with 'usbraw:'.
static const char * parse_selector(const char * selector, std::string & error)
{
  if (!selector) {
    error = "raw USB selector is missing";
    return nullptr;
  }
  const bool explicit_raw = darwin_usb_is_explicit_name(selector);
  const char * value = strip_bsd_device_path(explicit_raw
    ? selector + sizeof(usbraw_prefix) - 1 : selector);
  if (!is_whole_disk_name(value)) {
    error = explicit_raw
      ? "usbraw: selector must name a whole disk (diskN, /dev/diskN, or /dev/rdiskN)"
      : "raw USB access requires a whole disk (diskN, /dev/diskN, or /dev/rdiskN)";
    return nullptr;
  }
  return value;
}

static io_service_t resolve_selector(const char * selector, std::string & error)
{
  const char * value = parse_selector(selector, error);
  if (!value)
    return MACH_PORT_NULL;
  CFMutableDictionaryRef matching = IOBSDNameMatching(MACH_PORT_NULL, 0, value);
  io_service_t selected = matching
    ? IOServiceGetMatchingService(MACH_PORT_NULL, matching) : MACH_PORT_NULL;
  if (!selected) {
    error = std::string("no I/O Registry service found for '") + value + "'";
    return MACH_PORT_NULL;
  }
  io_service_t usb_device = find_usb_device_ancestor(selected);
  IOObjectRelease(selected);
  if (!usb_device)
    error = "selected service is not attached to an IOUSBHostDevice";
  return usb_device;
}

static CFTypeRef copy_registry_property(io_service_t service, const char * key)
{
  CFStringRef property_key = CFStringCreateWithCString(kCFAllocatorDefault,
    key, kCFStringEncodingUTF8);
  if (!property_key)
    return 0;
  CFTypeRef value = IORegistryEntryCreateCFProperty(service, property_key,
    kCFAllocatorDefault, 0);
  CFRelease(property_key);
  return value;
}

static bool get_registry_number(io_service_t service, const char * key,
  uint32_t & value)
{
  CFTypeRef property = copy_registry_property(service, key);
  if (!property)
    return false;
  int64_t number = 0;
  const bool ok = CFGetTypeID(property) == CFNumberGetTypeID()
    && CFNumberGetValue((CFNumberRef)property, kCFNumberSInt64Type, &number)
    && number >= 0 && number <= UINT32_MAX;
  CFRelease(property);
  if (ok)
    value = (uint32_t)number;
  return ok;
}

static bool get_registry_boolean(io_service_t service, const char * key)
{
  CFTypeRef property = copy_registry_property(service, key);
  if (!property)
    return false;
  const bool value = CFGetTypeID(property) == CFBooleanGetTypeID()
    && CFBooleanGetValue((CFBooleanRef)property);
  CFRelease(property);
  return value;
}

static std::string get_registry_string(io_service_t service, const char * key)
{
  CFTypeRef property = copy_registry_property(service, key);
  if (!property)
    return std::string();
  char buffer[1024] = {};
  const bool ok = CFGetTypeID(property) == CFStringGetTypeID()
    && CFStringGetCString((CFStringRef)property, buffer, sizeof(buffer),
      kCFStringEncodingUTF8);
  CFRelease(property);
  return ok ? std::string(buffer) : std::string();
}

static darwin_usb_protocol get_mass_storage_protocol(io_service_t device,
  uint8_t & interface_number)
{
  io_iterator_t iterator = MACH_PORT_NULL;
  // Only direct interfaces belong to this device.  Recursing here would also
  // discover disks behind a hub and incorrectly treat the hub as storage.
  if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &iterator)
      != KERN_SUCCESS)
    return darwin_usb_protocol::none;
  unsigned interfaces = 0;
  darwin_usb_protocol protocol = darwin_usb_protocol::none;
  io_service_t service;
  while ((service = IOIteratorNext(iterator))) {
    if (IOObjectConformsTo(service, "IOUSBHostInterface")) {
      ++interfaces;
      uint32_t cls = 0, subcls = 0, wire = 0, number = 0;
      if (get_registry_number(service, kUSBInterfaceClass, cls)
          && get_registry_number(service, kUSBInterfaceSubClass, subcls)
          && get_registry_number(service, kUSBInterfaceProtocol, wire)
          && get_registry_number(service, kUSBInterfaceNumber, number)
          && cls == kUSBMassStorageInterfaceClass
          && subcls == kUSBMassStorageSCSISubClass && number <= 255) {
        interface_number = (uint8_t)number;
        if (wire == 0x50)
          protocol = darwin_usb_protocol::bot;
        else if (wire == 0x62)
          protocol = darwin_usb_protocol::uasp;
      }
    }
    IOObjectRelease(service);
  }
  const bool valid = IOIteratorIsValid(iterator);
  IOObjectRelease(iterator);
  if (!valid)
    return darwin_usb_protocol::none;
  return interfaces == 1 ? protocol : darwin_usb_protocol::none;
}

static bool has_block_storage_driver(io_service_t media)
{
  io_registry_entry_t provider = MACH_PORT_NULL;
  if (IORegistryEntryGetParentEntry(media, kIOServicePlane, &provider)
      != KERN_SUCCESS)
    return false;
  const bool physical = IOObjectConformsTo(provider, "IOBlockStorageDriver");
  IOObjectRelease(provider);
  return physical;
}

static void get_whole_disk_names(io_service_t device,
  std::vector<std::string> & names)
{
  names.clear();
  io_iterator_t iterator = MACH_PORT_NULL;
  if (IORegistryEntryCreateIterator(device, kIOServicePlane,
      kIORegistryIterateRecursively, &iterator) != KERN_SUCCESS)
    return;

  std::set<std::string> unique_names;
  io_service_t service = MACH_PORT_NULL;
  while ((service = IOIteratorNext(iterator))) {
    if (IOObjectConformsTo(service, kIOMediaClass)
        && get_registry_boolean(service, kIOMediaWholeKey)
        // APFS containers are also Whole IOMedia, but their immediate
        // providers are not block storage drivers. Keep only physical disks;
        // the caller separately decides whether their topology is supported.
        && has_block_storage_driver(service)) {
      std::string name = get_registry_string(service, kIOBSDNameKey);
      if (!name.empty())
        unique_names.insert(std::string("/dev/") + name);
    }
    IOObjectRelease(service);
  }
  const bool valid = IOIteratorIsValid(iterator);
  IOObjectRelease(iterator);
  if (!valid) {
    names.clear();
    return;
  }
  names.assign(unique_names.begin(), unique_names.end());
}

static std::string cf_string_to_string(CFStringRef value)
{
  if (!value)
    return std::string();
  CFIndex length = CFStringGetMaximumSizeForEncoding(CFStringGetLength(value),
    kCFStringEncodingUTF8) + 1;
  if (length <= 1)
    return std::string();
  std::vector<char> buffer((size_t)length);
  if (!CFStringGetCString(value, &buffer[0], length, kCFStringEncodingUTF8))
    return std::string();
  return std::string(&buffer[0]);
}


static void get_usb_identity(io_service_t service, darwin_usb_device_info & info)
{
  IORegistryEntryGetRegistryEntryID(service, &info.registry_id);
  uint32_t number = 0;
  if (get_registry_number(service, kUSBVendorID, number))
    info.vendor_id = (uint16_t)number;
  if (get_registry_number(service, kUSBProductID, number))
    info.product_id = (uint16_t)number;
  if (get_registry_number(service, kUSBDeviceReleaseNumber, number))
    info.device_version = (uint16_t)number;
}

static std::string description_string(CFDictionaryRef description,
  CFStringRef key)
{
  CFTypeRef value = CFDictionaryGetValue(description, key);
  if (!value || CFGetTypeID(value) != CFStringGetTypeID())
    return std::string();
  return cf_string_to_string((CFStringRef)value);
}

static std::string description_path(CFDictionaryRef description)
{
  CFTypeRef value = CFDictionaryGetValue(description,
    kDADiskDescriptionVolumePathKey);
  if (!value || CFGetTypeID(value) != CFURLGetTypeID())
    return std::string();
  UInt8 buffer[PATH_MAX] = {};
  if (!CFURLGetFileSystemRepresentation((CFURLRef)value, true, buffer,
      sizeof(buffer)))
    return std::string();
  return std::string((const char *)buffer);
}

// Releases a CoreFoundation object on scope exit.
struct cf_releaser
{
  void operator()(const void * object) const
  {
    if (object)
      CFRelease(object);
  }
};

// Releases an IOKit object on scope exit.
class io_ref
{
public:
  explicit io_ref(io_object_t object = MACH_PORT_NULL) : m_object(object) { }
  ~io_ref() { if (m_object) IOObjectRelease(m_object); }
  io_ref(const io_ref &) = delete;
  io_ref & operator=(const io_ref &) = delete;
  io_object_t * out() { return &m_object; }
  io_object_t get() const { return m_object; }
private:
  io_object_t m_object;
};

// Raw USB capture takes the whole device away from macOS. Refuse to do that
// while any volume from this device is mounted; the user must unmount first.
// Returns false (with error_message set) if the mount state cannot be
// determined.  On success 'mounted' is empty or names a mounted volume.
static bool check_mounted_volume(io_service_t device, std::string & mounted,
  std::string & error_message)
{
  mounted.clear();
  std::unique_ptr<std::remove_pointer<DASessionRef>::type, cf_releaser>
    session(DASessionCreate(kCFAllocatorDefault));
  if (!session) {
    error_message = "unable to create Disk Arbitration session";
    return false;
  }
  io_ref iterator;
  if (IORegistryEntryCreateIterator(device, kIOServicePlane,
      kIORegistryIterateRecursively, iterator.out()) != KERN_SUCCESS) {
    error_message = "unable to enumerate USB media for mount state";
    return false;
  }

  for (;;) {
    io_ref service(IOIteratorNext(iterator.get()));
    if (!service.get())
      break;
    if (!IOObjectConformsTo(service.get(), kIOMediaClass))
      continue;
    std::unique_ptr<std::remove_pointer<DADiskRef>::type, cf_releaser>
      disk(DADiskCreateFromIOMedia(kCFAllocatorDefault, session.get(),
        service.get()));
    if (!disk) {
      error_message = "unable to inspect USB media mount state";
      return false;
    }
    std::unique_ptr<std::remove_pointer<CFDictionaryRef>::type, cf_releaser>
      description(DADiskCopyDescription(disk.get()));
    if (!description) {
      error_message = "unable to read USB media mount state";
      return false;
    }
    const std::string path = description_path(description.get());
    if (path.empty())
      continue;
    if (path == "/") {
      error_message = "refusing to capture the device containing the root volume";
      return false;
    }
    const std::string bsd_name = description_string(description.get(),
      kDADiskDescriptionMediaBSDNameKey);
    mounted = bsd_name.empty() ? path : bsd_name;
    return true;
  }
  if (!IOIteratorIsValid(iterator.get())) {
    error_message = "USB media scan was invalidated";
    return false;
  }
  return true;
}

static bool is_lun_zero(const std::string & name)
{
  io_service_t service = IOServiceGetMatchingService(MACH_PORT_NULL,
    IOBSDNameMatching(MACH_PORT_NULL, 0, strip_bsd_device_path(name.c_str())));
  bool found = false;
  while (service) {
    CFTypeRef properties = copy_registry_property(service,
      kIOPropertyProtocolCharacteristicsKey);
    if (properties && CFGetTypeID(properties) == CFDictionaryGetTypeID()) {
      CFTypeRef value = CFDictionaryGetValue((CFDictionaryRef)properties,
        CFSTR(kIOPropertySCSILogicalUnitNumberKey));
      int64_t lun = -1;
      if (value && CFGetTypeID(value) == CFNumberGetTypeID()
          && CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &lun)) {
        found = (lun == 0);
        CFRelease(properties);
        IOObjectRelease(service);
        return found;
      }
    }
    if (properties)
      CFRelease(properties);
    io_service_t parent = MACH_PORT_NULL;
    if (!IOObjectConformsTo(service, "IOUSBHostInterface"))
      IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent);
    IOObjectRelease(service);
    service = parent;
  }
  return false;
}

static bool get_device_info(io_service_t service,
  darwin_usb_device_info & info)
{
  info = darwin_usb_device_info();
  info.protocol = get_mass_storage_protocol(service, info.interface_number);
  if (info.protocol == darwin_usb_protocol::none)
    return false;

  std::vector<std::string> names;
  get_whole_disk_names(service, names);
  if (names.size() != 1 || !is_lun_zero(names[0]))
    return false;
  info.device_name = names[0];
  get_usb_identity(service, info);
  if (!info.registry_id)
    return false;
  return true;
}
static bool reset_usb_configuration(IOUSBHostDevice * device, std::string & error)
{
  const auto * descriptor = [device configurationDescriptor];
  if (!descriptor || !descriptor->bConfigurationValue) {
    error = "captured USB device has no active configuration";
    return false;
  }
  const uint8_t configuration = descriptor->bConfigurationValue;
  NSError * ns_error = nil;
  if (![device configureWithValue:0 matchInterfaces:NO error:&ns_error]
      || ![device configureWithValue:configuration matchInterfaces:NO error:&ns_error]) {
    error = std::string("unable to reset captured USB configuration: ")
      + ns_error_string(ns_error);
    return false;
  }
  return true;
}

static IOUSBHostInterface * find_mass_storage_interface(IOUSBHostDevice * device,
  uint8_t interface_number, std::string & error)
{
  // Kernel matching/termination is asynchronous. Wait for this captured
  // device's service tree to become quiet before opening its interface.
  // This is an IOKit completion condition, not a fixed startup delay.
  mach_timespec_t quiet_timeout = { 5, 0 };
  kern_return_t quiet = IOServiceWaitQuiet([device ioService], &quiet_timeout);
  if (quiet != KERN_SUCCESS) {
    char detail[96];
    snprintf(detail, sizeof(detail), "captured USB service did not become quiet (0x%08x)",
      (unsigned)quiet);
    error = detail;
    return nil;
  }
  io_iterator_t iterator = MACH_PORT_NULL;
  if (IORegistryEntryGetChildIterator([device ioService], kIOServicePlane,
      &iterator) != KERN_SUCCESS) {
    error = "unable to enumerate captured USB interfaces";
    return nil;
  }
  IOUSBHostInterface * result = nil;
  io_service_t service;
  while ((service = IOIteratorNext(iterator))) {
    uint32_t number = 0;
    bool selected = IOObjectConformsTo(service, "IOUSBHostInterface")
      && get_registry_number(service, kUSBInterfaceNumber, number)
      && number == interface_number;
    if (selected) {
      NSError * ns_error = nil;
      result = [[IOUSBHostInterface alloc] initWithIOService:service
        options:IOUSBHostObjectInitOptionsNone queue:nil error:&ns_error
        interestHandler:nil];
      if (!result) {
        error = ns_error_string(ns_error);
        if ((IOReturn)[ns_error code] == kIOReturnNotPermitted
            || (IOReturn)[ns_error code] == kIOReturnNotPrivileged) {
          error += "; run as root from the logged-in user's session (for example, sudo in Terminal)";
        }
        else if ((IOReturn)[ns_error code] == kIOReturnInternalError) {
          // macOS gates USB mass-storage interfaces behind the Removable
          // Volumes privacy permission.  Full Disk Access also satisfies it.
          error += "; macOS may require Removable Volumes or Full Disk Access for the calling terminal/app in System Settings > Privacy & Security";
        }
      }
    }
    IOObjectRelease(service);
    if (selected)
      break;
  }
  IOObjectRelease(iterator);
  if (result) {
    const IOUSBInterfaceDescriptor * descriptor = [result interfaceDescriptor];
    if (descriptor && descriptor->bInterfaceNumber == interface_number
        && descriptor->bInterfaceClass == kUSBMassStorageInterfaceClass
        && descriptor->bInterfaceSubClass == kUSBMassStorageSCSISubClass
        && (descriptor->bInterfaceProtocol == 0x50
            || descriptor->bInterfaceProtocol == 0x62)) {
      return result;
    }
    [result destroy];
    [result release];
  }
  if (error.empty())
    error = "selected USB storage interface changed during capture";
  return nil;
}

static bool copy_bot_pipes(IOUSBHostInterface * interface,
  IOUSBHostPipe * & bulk_in, IOUSBHostPipe * & bulk_out, std::string & error)
{
  bulk_in = nil;
  bulk_out = nil;
  error.clear();

  const IOUSBConfigurationDescriptor * configuration =
    [interface configurationDescriptor];
  const IOUSBInterfaceDescriptor * interface_descriptor =
    [interface interfaceDescriptor];
  if (!configuration || !interface_descriptor) {
    error = "BOT interface descriptors are unavailable";
    return false;
  }

  const IOUSBDescriptorHeader * descriptor =
    (const IOUSBDescriptorHeader *)interface_descriptor;
  while ((descriptor = IOUSBGetNextDescriptor(configuration, descriptor))) {
    if (descriptor->bDescriptorType == kUSBInterfaceDesc)
      break;
    if (descriptor->bDescriptorType != kUSBEndpointDesc)
      continue;
    if (descriptor->bLength < sizeof(IOUSBEndpointDescriptor)) {
      error = "BOT endpoint descriptor is truncated";
      break;
    }
    const auto * endpoint = (const IOUSBEndpointDescriptor *)descriptor;
    if ((endpoint->bmAttributes & kIOUSBEndpointDescriptorTransferType)
        != kIOUSBEndpointDescriptorTransferTypeBulk)
      continue;

    NSError * ns_error = nil;
    IOUSBHostPipe * pipe = [interface
      copyPipeWithAddress:endpoint->bEndpointAddress error:&ns_error];
    if (!pipe) {
      error = std::string("unable to open BOT bulk pipe: ")
        + ns_error_string(ns_error);
      break;
    }

    if (endpoint->bEndpointAddress & kIOUSBEndpointDescriptorDirection) {
      if (!bulk_in)
        bulk_in = pipe;
      else
        [pipe release];
    }
    else {
      if (!bulk_out)
        bulk_out = pipe;
      else
        [pipe release];
    }
  }

  if (error.empty() && bulk_in && bulk_out)
    return true;

  if (bulk_in)
    [bulk_in release];
  if (bulk_out)
    [bulk_out release];
  bulk_in = bulk_out = nil;
  if (error.empty())
    error = "BOT interface does not expose one bulk-in and one bulk-out pipe";
  return false;
}

static bool uas_pipe_direction_is_valid(uint8_t pipe_id, uint8_t address)
{
  const bool input = !!(address & kIOUSBEndpointDescriptorDirection);
  return ((pipe_id == 1 || pipe_id == 4) ? !input : input);
}

static bool assign_uas_pipe(uint8_t pipe_id, IOUSBHostPipe * pipe,
  IOUSBHostPipe * & command, IOUSBHostPipe * & status,
  IOUSBHostPipe * & data_in, IOUSBHostPipe * & data_out)
{
  IOUSBHostPipe ** destination = 0;
  switch (pipe_id) {
    case 1: destination = &command; break;
    case 2: destination = &status; break;
    case 3: destination = &data_in; break;
    case 4: destination = &data_out; break;
    default: return false;
  }
  if (*destination)
    return false;
  *destination = pipe;
  return true;
}

static void release_uas_pipes(IOUSBHostPipe * & command,
  IOUSBHostPipe * & status, IOUSBHostPipe * & data_in,
  IOUSBHostPipe * & data_out)
{
  if (command)
    [command release];
  if (status)
    [status release];
  if (data_in)
    [data_in release];
  if (data_out)
    [data_out release];
  command = status = data_in = data_out = nil;
}

static bool copy_uas_pipes(IOUSBHostInterface * interface,
  IOUSBHostPipe * & command, IOUSBHostPipe * & status,
  IOUSBHostPipe * & data_in, IOUSBHostPipe * & data_out, std::string & error)
{
  command = status = data_in = data_out = nil;
  const IOUSBConfigurationDescriptor * configuration =
    [interface configurationDescriptor];
  const IOUSBInterfaceDescriptor * interface_descriptor =
    [interface interfaceDescriptor];
  if (!configuration || !interface_descriptor) {
    error = "UASP interface descriptors are unavailable";
    return false;
  }

  // Walk within this alternate setting explicitly. Some IOUSBHost versions
  // return no descriptors from IOUSBGetNextAssociatedDescriptor, even though
  // IOUSBGetNextDescriptor can enumerate the same valid configuration.
  const IOUSBDescriptorHeader * descriptor =
    (const IOUSBDescriptorHeader *)interface_descriptor;
  const IOUSBEndpointDescriptor * endpoint = 0;
  while ((descriptor = IOUSBGetNextDescriptor(configuration, descriptor))) {
    if (descriptor->bDescriptorType == kUSBInterfaceDesc)
      break;
    if (descriptor->bDescriptorType == kUSBEndpointDesc) {
      if (descriptor->bLength < sizeof(IOUSBEndpointDescriptor)) {
        release_uas_pipes(command, status, data_in, data_out);
        error = "UASP endpoint descriptor is truncated";
        return false;
      }
      endpoint = (const IOUSBEndpointDescriptor *)descriptor;
      continue;
    }
    if (!endpoint || descriptor->bDescriptorType != kUSBClassSpecificDescriptor
        || descriptor->bLength < sizeof(UASPipeDescriptor))
      continue;

    const UASPipeDescriptor * usage = (const UASPipeDescriptor *)descriptor;
    if (usage->bPipeID < 1 || usage->bPipeID > 4)
      continue;
    if ((endpoint->bmAttributes & kIOUSBEndpointDescriptorTransferType)
          != kIOUSBEndpointDescriptorTransferTypeBulk
        || !uas_pipe_direction_is_valid(usage->bPipeID,
          endpoint->bEndpointAddress)) {
      release_uas_pipes(command, status, data_in, data_out);
      error = "UASP pipe-usage descriptor has an invalid endpoint";
      return false;
    }

    NSError * ns_error = nil;
    IOUSBHostPipe * pipe = [interface
      copyPipeWithAddress:endpoint->bEndpointAddress error:&ns_error];
    if (!pipe) {
      release_uas_pipes(command, status, data_in, data_out);
      error = std::string("unable to open UASP pipe: ")
        + ns_error_string(ns_error);
      return false;
    }
    if (!assign_uas_pipe(usage->bPipeID, pipe, command, status, data_in,
        data_out)) {
      [pipe release];
      release_uas_pipes(command, status, data_in, data_out);
      error = "UASP pipe-usage descriptors are duplicated or invalid";
      return false;
    }
    endpoint = 0;
  }

  if (command && status && data_in && data_out)
    return true;
  release_uas_pipes(command, status, data_in, data_out);
  error = "UASP interface does not expose all four required pipe usages";
  return false;
}

static void disable_uas_streams(darwin_usb_handle * handle)
{
  if (!handle->uas_streams_enabled)
    return;
  if (handle->uas_status_stream)
    [handle->uas_status_stream release];
  if (handle->uas_data_in_stream)
    [handle->uas_data_in_stream release];
  if (handle->uas_data_out_stream)
    [handle->uas_data_out_stream release];
  handle->uas_status_stream = nil;
  handle->uas_data_in_stream = nil;
  handle->uas_data_out_stream = nil;
  [handle->uas_status disableStreamsWithError:nil];
  [handle->uas_data_in disableStreamsWithError:nil];
  [handle->uas_data_out disableStreamsWithError:nil];
  handle->uas_streams_enabled = false;
}

static bool uas_stream_setup_failed(bool require_streams, NSError * error,
  std::string & error_message)
{
  if (!require_streams)
    return true; // Non-stream UASP fallback.
  error_message = std::string("this bridge requires UASP streams: ")
    + ns_error_string(error);
  return false;
}

static bool disable_pipe_streams(IOUSBHostPipe * const * pipes, size_t count,
  std::string & error_message)
{
  for (size_t i = 0; i < count; ++i) {
    NSError * error = nil;
    if (![pipes[i] disableStreamsWithError:&error]) {
      error_message = std::string("unable to roll back UASP streams: ")
        + ns_error_string(error);
      return false;
    }
  }
  return true;
}

static bool try_enable_uas_streams(darwin_usb_handle * handle,
  std::string & error_message)
{
  IOUSBHostPipe * const pipes[3] = {
    handle->uas_status, handle->uas_data_in, handle->uas_data_out
  };
  IOUSBHostStream * * const streams[3] = {
    &handle->uas_status_stream, &handle->uas_data_in_stream,
    &handle->uas_data_out_stream
  };

  NSError * error = nil;
  size_t enabled = 0;
  while (enabled < 3 && [pipes[enabled] enableStreamsWithError:&error])
    ++enabled;
  bool ok = (enabled == 3);
  for (size_t i = 0; ok && i < 3; ++i) {
    *streams[i] = [pipes[i] copyStreamWithStreamID:1 error:&error];
    ok = (*streams[i] != nil);
  }
  if (ok) {
    handle->uas_streams_enabled = true;
    return true;
  }

  // Roll back whatever was set up.
  for (size_t i = 0; i < 3; ++i) {
    if (*streams[i]) {
      [*streams[i] release];
      *streams[i] = nil;
    }
  }
  if (!disable_pipe_streams(pipes, enabled, error_message))
    return false;
  return uas_stream_setup_failed(handle->uasp_requires_streams, error,
    error_message);
}

static uint32_t get_le32(const uint8_t * value)
{
  return ((uint32_t)value[0] << 0) | ((uint32_t)value[1] << 8)
    | ((uint32_t)value[2] << 16) | ((uint32_t)value[3] << 24);
}

static void put_le32(uint8_t * value, uint32_t number)
{
  value[0] = (uint8_t)(number >> 0);
  value[1] = (uint8_t)(number >> 8);
  value[2] = (uint8_t)(number >> 16);
  value[3] = (uint8_t)(number >> 24);
}

static bool pipe_transfer(IOUSBHostPipe * pipe, void * buffer, size_t length,
  bool input, unsigned timeout, size_t & transferred, std::string & error,
  IOReturn * status = nullptr)
{
  transferred = 0;
  if (status)
    *status = kIOReturnSuccess;
  NSMutableData * data = nil;
  if (length) {
    data = input
      ? [[NSMutableData alloc] initWithLength:length]
      : [[NSMutableData alloc] initWithBytes:buffer length:length];
  }

  NSError * ns_error = nil;
  NSUInteger count = 0;
  BOOL ok = [pipe sendIORequestWithData:data
    bytesTransferred:&count
    completionTimeout:(timeout ? timeout : 60)
    error:&ns_error];

  transferred = std::min(length, (size_t)count);
  if (input && data && transferred)
    memcpy(buffer, [data bytes], transferred);
  [data release];

  if (!ok) {
    if (status)
      *status = (ns_error ? (IOReturn)[ns_error code] : kIOReturnError);
    error = ns_error_string(ns_error);
    return false;
  }
  return true;
}

static bool bot_reset_recovery(darwin_usb_handle * handle,
  std::string * error_message = nullptr)
{
  IOUSBDeviceRequest request = {};
  request.bmRequestType = 0x21; // host-to-device, class, interface
  request.bRequest = 0xff;      // Bulk-Only Mass Storage Reset
  request.wIndex = handle->interface_number;
  NSError * error = nil;
  bool reset = [handle->device sendDeviceRequest:request data:nil bytesTransferred:nil
    completionTimeout:5 error:&error];
  NSError * input_error = nil, * output_error = nil;
  bool input = [handle->bulk_in clearStallWithError:&input_error];
  bool output = [handle->bulk_out clearStallWithError:&output_error];
  if (reset && input && output)
    return true;
  if (error_message)
    *error_message = std::string("BOT reset recovery failed: ")
      + ns_error_string(!reset ? error : !input ? input_error : output_error);
  return false;
}

static void bot_mark_failed(darwin_usb_handle * handle,
  std::string & error_message)
{
  std::string reset_error;
  if (!bot_reset_recovery(handle, &reset_error)) {
    handle->transport_failed = true;
    if (!reset_error.empty())
      error_message += std::string("; ") + reset_error;
  }
}

// Report a BOT failure and attempt reset recovery.
static bool bot_fail(darwin_usb_handle * handle, int & error_number,
  std::string & error_message, const std::string & message)
{
  error_number = EIO;
  error_message = message;
  bot_mark_failed(handle, error_message);
  return false;
}

static bool bot_execute(darwin_usb_handle * handle, const uint8_t * cdb,
  size_t cdb_length, int direction, void * data, size_t data_length,
  unsigned timeout, bot_result & result, int & error_number,
  std::string & error_message)
{
  if (!cdb || !cdb_length || cdb_length > 16 || data_length > UINT32_MAX) {
    error_number = EINVAL;
    error_message = "BOT request has an invalid CDB or transfer length";
    return false;
  }

  uint32_t tag = ++handle->next_tag;
  if (!tag)
    tag = ++handle->next_tag;

  uint8_t cbw[31] = {};
  put_le32(cbw + 0, 0x43425355); // 'USBC'
  put_le32(cbw + 4, tag);
  put_le32(cbw + 8, (uint32_t)data_length);
  cbw[12] = (direction == DXFER_FROM_DEVICE ? 0x80 : 0x00);
  cbw[13] = 0; // Only LUN 0 is supported.
  cbw[14] = (uint8_t)cdb_length;
  memcpy(cbw + 15, cdb, cdb_length);
  if (scsi_debugmode) {
    lib_printf(" [USB BOT: tag=%u, transfer=%lu, CDB:", tag, (unsigned long)data_length);
    for (size_t i = 0; i < cdb_length; ++i)
      lib_printf(" %02x", cdb[i]);
    lib_printf("]\n");
  }

  size_t transferred = 0;
  std::string transfer_error;
  if (!pipe_transfer(handle->bulk_out, cbw, sizeof(cbw), false, timeout,
      transferred, transfer_error) || transferred != sizeof(cbw)) {
    return bot_fail(handle, error_number, error_message,
      std::string("BOT CBW transfer failed: ")
      + (transfer_error.empty() ? "short transfer" : transfer_error));
  }

  bool data_ok = true;
  bool data_stalled = false;
  size_t data_transferred = 0;
  if (data_length) {
    IOUSBHostPipe * data_pipe = (direction == DXFER_FROM_DEVICE
      ? handle->bulk_in : handle->bulk_out);
    IOReturn data_status = kIOReturnSuccess;
    data_ok = pipe_transfer(data_pipe, data, data_length,
      direction == DXFER_FROM_DEVICE, timeout, data_transferred,
      transfer_error, &data_status);
    if (!data_ok) {
      if (data_status == kUSBHostReturnPipeStalled) {
        NSError * clear_error = nil;
        if ([data_pipe clearStallWithError:&clear_error])
          data_stalled = true;
        else
          transfer_error = std::string("unable to clear data STALL: ")
            + ns_error_string(clear_error);
      }
      else
        [data_pipe clearStallWithError:nil];
    }
    if (scsi_debugmode > 1 && data_transferred) {
      lib_printf("  USB BOT data: %lu bytes, %s\n", (unsigned long)data_transferred,
        data_ok ? "success" : "failed");
      dStrHex((const uint8_t *)data,
        (int)std::min(data_transferred, (size_t)(scsi_debugmode > 2 ? 4096 : 64)), 0);
    }
  }

  uint8_t csw[13] = {};
  size_t csw_length = 0;
  std::string csw_error;
  IOReturn csw_status = kIOReturnSuccess;
  bool csw_ok = pipe_transfer(handle->bulk_in, csw, sizeof(csw), true,
    timeout, csw_length, csw_error, &csw_status);
  // BOT 5.3.3: clear a stalled status pipe and attempt to receive the CSW
  // once more. Do not replay the command or its data phase.
  if (!csw_ok && csw_status == kUSBHostReturnPipeStalled) {
    NSError * clear_error = nil;
    if ([handle->bulk_in clearStallWithError:&clear_error]) {
      if (scsi_debugmode)
        lib_printf("  USB BOT: cleared status STALL, retrying CSW\n");
      csw_error.clear();
      csw_ok = pipe_transfer(handle->bulk_in, csw, sizeof(csw), true,
        timeout, csw_length, csw_error);
    }
    else
      csw_error = std::string("unable to clear status STALL: ")
        + ns_error_string(clear_error);
  }
  if (scsi_debugmode > 1) {
    lib_printf("  USB BOT CSW: %lu bytes\n", (unsigned long)csw_length);
    dStrHex(csw, (int)csw_length, 0);
  }
  if (!csw_ok || csw_length != sizeof(csw)
      || get_le32(csw + 0) != 0x53425355 || get_le32(csw + 4) != tag
      || csw[12] > 2) {
    return bot_fail(handle, error_number, error_message,
      std::string("BOT CSW validation failed: ")
      + (csw_error.empty() ? "invalid signature, tag, length, or status"
                           : csw_error));
  }

  result.residue = get_le32(csw + 8);
  result.status = csw[12];
  if (result.status == 2)
    return bot_fail(handle, error_number, error_message, "BOT phase error");
  if (result.residue > data_length)
    return bot_fail(handle, error_number, error_message,
      "BOT CSW residue exceeds the requested transfer length");
  // Some JMicron bridges report the entire transfer as CSW residue even
  // after a complete, successful transfer.  This is seen for the JMS583 NVMe
  // data-in step, plain SAT ATA pass-through and SCT request blocks on
  // USB-SATA bridges (e.g. 0x152d:0x2351).  If the wire delivered the full
  // requested length in either direction, the residue cannot mean "nothing
  // transferred": treat it as zero.  Genuinely short transfers and failed
  // commands keep their reported residue.
  if (result.status == 0 && data_length
      && data_transferred == data_length
      && result.residue == data_length)
    result.residue = 0;
  // BOT residue describes relevant/processed data, not necessarily all bytes
  // transferred on the wire: data-in may be padded and data-out discarded.
  if (data_length && data_ok
      && data_transferred < data_length - result.residue) {
    return bot_fail(handle, error_number, error_message,
      strprintf("BOT data length and CSW residue are inconsistent "
        "(requested=%lu, transferred=%lu, residue=%u, status=%u, direction=%d, opcode=0x%02x)",
        (unsigned long)data_length, (unsigned long)data_transferred,
        result.residue, result.status, direction, cdb[0]));
  }
  if (!data_ok) {
    // BOT permits a short data phase terminated by a STALL when the CSW is
    // successful and its residue accounts for the bytes not transferred.
    const bool recovered_short = data_stalled
      && (result.status == 0 || result.status == 1)
      && data_transferred <= data_length
      && data_transferred >= data_length - result.residue;
    if (!recovered_short)
      return bot_fail(handle, error_number, error_message,
        std::string("BOT data transfer failed: ") + transfer_error);
    if (scsi_debugmode)
      lib_printf("  USB BOT: accepted short data phase (%lu + %u = %lu)\n",
        (unsigned long)data_transferred, result.residue,
        (unsigned long)data_length);
  }
  return true;
}

struct uas_async_transfer
{
  NSMutableData * data;
  dispatch_semaphore_t semaphore;
  IOUSBHostPipe * pipe;
  IOReturn status = kIOReturnNotReady;
  NSUInteger bytes_transferred = 0;

  uas_async_transfer(void * buffer, size_t length, bool input, IOUSBHostPipe * source)
    : data(input ? [[NSMutableData alloc] initWithLength:length]
                 : [[NSMutableData alloc] initWithBytes:buffer length:length]),
      semaphore(dispatch_semaphore_create(0)), pipe([source retain]) { }
  ~uas_async_transfer()
  {
    [data release];
    [pipe release];
    dispatch_release(semaphore);
  }
};

typedef std::shared_ptr<uas_async_transfer> uas_transfer_ptr;

static uas_transfer_ptr enqueue_uas_pipe_transfer(IOUSBHostPipe * pipe,
  void * buffer, size_t length, bool input, unsigned timeout,
  std::string & error_message)
{
  uas_transfer_ptr request = std::make_shared<uas_async_transfer>(buffer, length,
    input, pipe);
  NSError * ns_error = nil;
  BOOL ok = [pipe enqueueIORequestWithData:request->data
    completionTimeout:(timeout ? timeout : 60) error:&ns_error
    completionHandler:^(IOReturn status, NSUInteger bytes_transferred) {
      request->status = status;
      request->bytes_transferred = bytes_transferred;
      dispatch_semaphore_signal(request->semaphore);
    }];
  if (!ok) {
    error_message = ns_error_string(ns_error);
    return uas_transfer_ptr();
  }
  return request;
}

static uas_transfer_ptr enqueue_uas_stream_transfer(IOUSBHostStream * stream,
  void * buffer, size_t length, bool input, std::string & error_message)
{
  uas_transfer_ptr request = std::make_shared<uas_async_transfer>(buffer, length,
    input, [stream hostPipe]);
  NSError * ns_error = nil;
  BOOL ok = [stream enqueueIORequestWithData:request->data error:&ns_error
    completionHandler:^(IOReturn status, NSUInteger bytes_transferred) {
      request->status = status;
      request->bytes_transferred = bytes_transferred;
      dispatch_semaphore_signal(request->semaphore);
    }];
  if (!ok) {
    error_message = ns_error_string(ns_error);
    return uas_transfer_ptr();
  }
  return request;
}

static bool cancel_uas_async_transfer(const uas_transfer_ptr & request)
{
  if (!request || !dispatch_semaphore_wait(request->semaphore, DISPATCH_TIME_NOW))
    return true;
  // A failed or stalled synchronous abort must not turn a command timeout
  // into an unbounded wait.  The completion block keeps its buffers alive.
  if (![request->pipe abortWithOption:IOUSBHostAbortOptionAsynchronous error:nil])
    return false;
  return !dispatch_semaphore_wait(request->semaphore,
    dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC));
}

static bool finish_uas_async_transfer(const uas_transfer_ptr & request,
  void * buffer, size_t length, bool input, unsigned timeout,
  size_t & transferred, std::string & error_message)
{
  const unsigned timeout_seconds = (timeout ? timeout : 60);
  dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW,
    (int64_t)timeout_seconds * NSEC_PER_SEC);
  if (dispatch_semaphore_wait(request->semaphore, deadline)) {
    const bool cancelled = cancel_uas_async_transfer(request);
    error_message = cancelled ? "UASP transfer timed out"
      : "UASP transfer timed out; cancellation did not complete";
    return false;
  }
  transferred = std::min(length, (size_t)request->bytes_transferred);
  if (input && transferred)
    memcpy(buffer, [request->data bytes], transferred);
  if (request->status != kIOReturnSuccess) {
    char buffer_text[80];
    snprintf(buffer_text, sizeof(buffer_text),
      "UASP transfer failed with IOReturn 0x%08x", (unsigned)request->status);
    error_message = buffer_text;
    return false;
  }
  return true;
}

static uint16_t get_be16(const uint8_t * value)
{
  return ((uint16_t)value[0] << 8) | value[1];
}

static void put_be16(uint8_t * value, uint16_t number)
{
  value[0] = (uint8_t)(number >> 8);
  value[1] = (uint8_t)number;
}

static bool parse_uas_status(const uint8_t * status, size_t status_length,
  scsi_cmnd_io * iop, int & error_number, std::string & error_message)
{
  if (status_length < 4 || get_be16(status + 2) != 1) {
    error_number = EIO;
    error_message = "UASP status IU has an invalid length or tag";
    return false;
  }

  if (status[0] == 0x04) { // RESPONSE IU is reserved for task management.
    error_number = EIO;
    error_message = "unexpected UASP response IU for a SCSI command";
    return false;
  }
  if (status[0] != 0x03 || status_length < 16) {
    error_number = EIO;
    error_message = "UASP command completed with an unexpected IU";
    return false;
  }

  iop->scsi_status = status[6];
  const size_t sense_length = get_be16(status + 14);
  if (sense_length > status_length - 16) {
    error_number = EIO;
    error_message = "UASP sense IU length exceeds the received status data";
    return false;
  }
  if (iop->sensep && iop->max_sense_len && sense_length) {
    iop->resp_sense_len = std::min(iop->max_sense_len, sense_length);
    memcpy(iop->sensep, status + 16, iop->resp_sense_len);
  }
  return true;
}

static bool uas_status_is_success_or_sense(const scsi_cmnd_io * iop,
  int & error_number, std::string & error_message)
{
  if (!iop->scsi_status)
    return true;
  if (iop->scsi_status == SCSI_STATUS_CHECK_CONDITION
      && iop->resp_sense_len > 0)
    return true;
  error_number = EIO;
  error_message = strprintf("UASP SCSI status 0x%02x", iop->scsi_status);
  return false;
}

static void abort_uas_transport(darwin_usb_handle * handle)
{
  [handle->uas_command abortWithOption:IOUSBHostAbortOptionAsynchronous error:nil];
  [handle->uas_status abortWithOption:IOUSBHostAbortOptionAsynchronous error:nil];
  [handle->uas_data_in abortWithOption:IOUSBHostAbortOptionAsynchronous error:nil];
  [handle->uas_data_out abortWithOption:IOUSBHostAbortOptionAsynchronous error:nil];
  handle->transport_failed = true;
}

static bool uas_execute_with_streams(darwin_usb_handle * handle,
  scsi_cmnd_io * iop, const uint8_t * command_iu, size_t command_iu_length,
  int & error_number, std::string & error_message)
{
  uint8_t status_iu[16 + 0xff] = {};
  uas_transfer_ptr status_request = enqueue_uas_stream_transfer(
    handle->uas_status_stream, status_iu, sizeof(status_iu), true,
    error_message);
  if (!status_request) {
    error_number = EIO;
    return false;
  }

  uas_transfer_ptr data_request;
  if (iop->dxfer_len) {
    IOUSBHostStream * stream = (iop->dxfer_dir == DXFER_FROM_DEVICE
      ? handle->uas_data_in_stream : handle->uas_data_out_stream);
    data_request = enqueue_uas_stream_transfer(stream, iop->dxferp,
      iop->dxfer_len, iop->dxfer_dir == DXFER_FROM_DEVICE, error_message);
    if (!data_request) {
      cancel_uas_async_transfer(status_request);
      error_number = EIO;
      return false;
    }
  }

  size_t command_length = 0;
  std::string command_error;
  if (!pipe_transfer(handle->uas_command, (void *)command_iu,
      command_iu_length, false, iop->timeout, command_length, command_error)
      || command_length != command_iu_length) {
    cancel_uas_async_transfer(status_request);
    cancel_uas_async_transfer(data_request);
    error_number = EIO;
    error_message = std::string("UASP command IU transfer failed: ")
      + (command_error.empty() ? "short transfer" : command_error);
    return false;
  }

  size_t status_length = 0;
  if (!finish_uas_async_transfer(status_request, status_iu,
      sizeof(status_iu), true, iop->timeout, status_length, error_message)) {
    error_message = "UASP status: " + error_message;
    cancel_uas_async_transfer(data_request);
    error_number = EIO;
    return false;
  }
  if (!parse_uas_status(status_iu, status_length, iop, error_number,
      error_message)) {
    cancel_uas_async_transfer(data_request);
    return false;
  }

  if (!data_request)
    return uas_status_is_success_or_sense(iop, error_number, error_message);
  if (iop->scsi_status) {
    if (!cancel_uas_async_transfer(data_request)) {
      error_number = EIO;
      error_message = "UASP data cancellation did not complete";
      return false;
    }
    iop->resid = (int)iop->dxfer_len;
    return uas_status_is_success_or_sense(iop, error_number, error_message);
  }

  size_t data_length = 0;
  if (!finish_uas_async_transfer(data_request, iop->dxferp, iop->dxfer_len,
      iop->dxfer_dir == DXFER_FROM_DEVICE, iop->timeout, data_length,
      error_message)) {
    error_message = "UASP data: " + error_message;
    error_number = EIO;
    return false;
  }
  iop->resid = (int)(iop->dxfer_len - data_length);
  return uas_status_is_success_or_sense(iop, error_number, error_message);
}

static bool uas_execute_without_streams(darwin_usb_handle * handle,
  scsi_cmnd_io * iop, const uint8_t * command_iu, size_t command_iu_length,
  int & error_number, std::string & error_message)
{
  uint8_t first_iu[16 + 0xff] = {};
  uas_transfer_ptr status_request = enqueue_uas_pipe_transfer(
    handle->uas_status, first_iu, sizeof(first_iu), true, iop->timeout,
    error_message);
  if (!status_request) {
    error_number = EIO;
    return false;
  }

  size_t command_length = 0;
  std::string command_error;
  if (!pipe_transfer(handle->uas_command, (void *)command_iu,
      command_iu_length, false, iop->timeout, command_length, command_error)
      || command_length != command_iu_length) {
    cancel_uas_async_transfer(status_request);
    error_number = EIO;
    error_message = std::string("UASP command IU transfer failed: ")
      + (command_error.empty() ? "short transfer" : command_error);
    return false;
  }

  size_t first_length = 0;
  if (!finish_uas_async_transfer(status_request, first_iu, sizeof(first_iu),
      true, iop->timeout, first_length, error_message)) {
    error_number = EIO;
    return false;
  }
  if (first_length < 4 || get_be16(first_iu + 2) != 1) {
    error_number = EIO;
    error_message = "UASP IU has an invalid length or tag";
    return false;
  }

  const uint8_t expected_ready = (iop->dxfer_dir == DXFER_FROM_DEVICE
    ? 0x06 : 0x07);
  if (!iop->dxfer_len || first_iu[0] != expected_ready) {
    if (iop->dxfer_len && first_iu[0] == 0x03)
      iop->resid = (int)iop->dxfer_len;
    if (!parse_uas_status(first_iu, first_length, iop, error_number,
        error_message))
      return false;
    return uas_status_is_success_or_sense(iop, error_number, error_message);
  }

  uint8_t final_iu[16 + 0xff] = {};
  uas_transfer_ptr final_status_request = enqueue_uas_pipe_transfer(
    handle->uas_status, final_iu, sizeof(final_iu), true, iop->timeout,
    error_message);
  if (!final_status_request) {
    error_number = EIO;
    return false;
  }

  IOUSBHostPipe * data_pipe = (iop->dxfer_dir == DXFER_FROM_DEVICE
    ? handle->uas_data_in : handle->uas_data_out);
  size_t data_length = 0;
  std::string data_error;
  if (!pipe_transfer(data_pipe, iop->dxferp, iop->dxfer_len,
      iop->dxfer_dir == DXFER_FROM_DEVICE, iop->timeout, data_length,
      data_error)) {
    cancel_uas_async_transfer(final_status_request);
    error_number = EIO;
    error_message = std::string("UASP data transfer failed: ") + data_error;
    return false;
  }
  iop->resid = (int)(iop->dxfer_len - data_length);

  size_t final_length = 0;
  if (!finish_uas_async_transfer(final_status_request, final_iu,
      sizeof(final_iu), true, iop->timeout, final_length, error_message)) {
    error_number = EIO;
    return false;
  }
  if (!parse_uas_status(final_iu, final_length, iop, error_number,
      error_message))
    return false;
  return uas_status_is_success_or_sense(iop, error_number, error_message);
}

static bool uas_execute(darwin_usb_handle * handle, scsi_cmnd_io * iop,
  int & error_number, std::string & error_message)
{
  if (iop->cmnd_len > 16) {
    error_number = EINVAL;
    error_message = "UASP supports CDBs up to 16 bytes";
    return false;
  }

  uint8_t command_iu[32] = {};
  command_iu[0] = 0x01;
  put_be16(command_iu + 2, 1); // QD1: UAS tag and stream ID are both 1.
  command_iu[4] = 0;           // SIMPLE task attribute.
  command_iu[6] = 0;           // No additional CDB bytes.
  // command_iu[8..15] is the flat-space representation of LUN 0.
  memcpy(command_iu + 16, iop->cmnd, iop->cmnd_len);

  const bool ok = handle->uas_streams_enabled
    ? uas_execute_with_streams(handle, iop, command_iu, sizeof(command_iu),
        error_number, error_message)
    : uas_execute_without_streams(handle, iop, command_iu, sizeof(command_iu),
        error_number, error_message);
  // A non-zero SCSI status means the command completed and a status IU was
  // received, so the transport remains synchronized.  Report it as a command
  // error (e.g. BUSY) without retiring the handle.  Abort only when
  // completion is unknown, i.e. a transport/protocol failure left the SCSI
  // status at zero.
  if (!ok && !iop->scsi_status)
    abort_uas_transport(handle);
  return ok;
}

// Register fields of a SAT ATA PASS-THROUGH(12/16) command.
struct sat_ata_regs
{
  uint8_t feature, lba_low, command;
};

static bool decode_sat_ata(const scsi_cmnd_io * iop, sat_ata_regs & regs)
{
  if (iop->cmnd[0] == SAT_ATA_PASSTHROUGH_16) {
    if (iop->cmnd_len < 16)
      return false;
    regs = { iop->cmnd[4], iop->cmnd[8], iop->cmnd[14] };
  }
  else {
    if (iop->cmnd_len < 12)
      return false;
    regs = { iop->cmnd[3], iop->cmnd[5], iop->cmnd[9] };
  }
  return true;
}

// SMART EXECUTE OFF-LINE IMMEDIATE starts a self-test.  Allow the standard
// off-line tests (including selective, which is a read scan of the ranges
// from the validated selective self-test log) and abort.  Captive tests
// (subcommands >= 0x80) block the drive for the duration of the run and are
// not allowed.
static bool ata_self_test_is_allowed(const scsi_cmnd_io * iop,
  const sat_ata_regs & regs)
{
  if (iop->dxfer_dir != DXFER_NONE || iop->dxfer_len)
    return false;
  switch (regs.lba_low) {
    case 0x00: // off-line immediate data collection
    case 0x01: // short off-line
    case 0x02: // extended off-line
    case 0x03: // conveyance off-line
    case 0x04: // selective off-line
    case 0x7f: // abort off-line self-test
      return true;
    default:
      return false;
  }
}

// Writing the selective self-test log (log 0x09) prepares a selective
// self-test, which is a read scan of the selected ranges.  Accept only a
// well-formed version 1 log with a valid SMART checksum.
static bool ata_selective_log_write_is_allowed(const scsi_cmnd_io * iop)
{
  if (iop->dxfer_dir != DXFER_TO_DEVICE || iop->dxfer_len != 512
      || !iop->dxferp)
    return false;
  const uint8_t * log = (const uint8_t *)iop->dxferp;
  const uint16_t version = (uint16_t)(log[0] | (log[1] << 8));
  if (version != 1)
    return false;
  unsigned sum = 0;
  for (unsigned i = 0; i < 512; ++i)
    sum += log[i];
  return (sum & 0xff) == 0; // ata_checksum() == 0
}

// SCT commands are request/response: the request is written to SMART log page
// 0xe0 with SMART WRITE LOG.  Only allow the read-only requests; Set, Restore
// and other actions may change or erase the drive and must stay blocked.
static bool ata_sct_read_is_allowed(const scsi_cmnd_io * iop)
{
  if (iop->dxfer_dir != DXFER_TO_DEVICE || iop->dxfer_len != 512
      || !iop->dxferp)
    return false;

  // Darwin is little-endian, so the SCT action/function words are stored
  // little-endian on the wire.
  const uint8_t * cmd = (const uint8_t *)iop->dxferp;
  const uint16_t action = (uint16_t)(cmd[0] | (cmd[1] << 8));
  const uint16_t function = (uint16_t)(cmd[2] | (cmd[3] << 8));
  switch (action) {
    case 3: // Error Recovery Control
      // 2 = Return Current, 4 = Return Power-on. 1/3/5 change the drive.
      return function == 2 || function == 4;
    case 5: // Data Table
      return function == 1; // Read Table
    default:
      return false;
  }
}

static bool ata_write_log_is_allowed(const scsi_cmnd_io * iop,
  const sat_ata_regs & regs)
{
  switch (regs.lba_low) { // log address
    case 0xe0: // SCT command/status log
      return ata_sct_read_is_allowed(iop);
    case 0x09: // selective self-test log
      return ata_selective_log_write_is_allowed(iop);
    default:
      return false;
  }
}

static bool ata_read_command_is_allowed(const scsi_cmnd_io * iop)
{
  sat_ata_regs regs;
  if (!decode_sat_ata(iop, regs))
    return false;

  switch (regs.command) {
    case 0xec: // IDENTIFY DEVICE
    case 0xa1: // IDENTIFY PACKET DEVICE
    case 0x2f: // READ LOG EXT
    case 0x47: // READ LOG DMA EXT
      return iop->dxfer_dir == DXFER_FROM_DEVICE;
    case 0xe5: // CHECK POWER MODE
      return iop->dxfer_dir == DXFER_NONE;
    case 0xb0: // SMART
      switch (regs.feature) {
        case 0xda: // RETURN STATUS
          return iop->dxfer_dir == DXFER_NONE;
        case 0xd4: // EXECUTE OFF-LINE IMMEDIATE: self-test
          return ata_self_test_is_allowed(iop, regs);
        case 0xd6: // WRITE LOG SECTOR
          return ata_write_log_is_allowed(iop, regs);
        case 0xd0: // READ DATA
        case 0xd1: // READ THRESHOLDS
        case 0xd5: // READ LOG SECTOR
          return iop->dxfer_dir == DXFER_FROM_DEVICE;
        default:
          return false;
      }
    default:
      return false;
  }
}

static bool jmicron_nvme_command_is_allowed(const scsi_cmnd_io * iop)
{
  if (iop->cmnd_len < 12)
    return false;
  const uint8_t protocol = iop->cmnd[1];
  if (protocol == 0x80) { // Submit the 512-byte NVMe command envelope.
    if (iop->dxfer_dir != DXFER_TO_DEVICE || iop->dxfer_len != 512
        || !iop->dxferp)
      return false;
    const uint8_t * command = iop->dxferp;
    if (memcmp(command, "NVME", 4))
      return false;
    const uint8_t opcode = command[8];
    if (opcode == 0x14) { // Device Self-test (admin, no data)
      // cdw10 (nvm_cmd[12], byte offset 48) carries the self-test code.
      const uint8_t code = command[48];
      return code == 0x01 || code == 0x02 || code == 0x0f;
    }
    return opcode == 0x02 || opcode == 0x06; // Get Log Page or Identify
  }
  if (protocol == 0x82 || protocol == 0x8f)
    return iop->dxfer_dir == DXFER_FROM_DEVICE;
  // No-data admin step (e.g. the data phase of Device Self-test).  It is
  // inert without the preceding, already-validated envelope.
  if (protocol == 0x81)
    return iop->dxfer_dir == DXFER_NONE && iop->dxfer_len == 0;
  return false;
}

static bool vendor_nvme_read_command_is_allowed(const scsi_cmnd_io * iop)
{
  if (iop->cmnd[0] == 0xe6) { // ASMedia
    return iop->cmnd_len >= 16 && iop->dxfer_dir == DXFER_FROM_DEVICE
      && (iop->cmnd[1] == 0x02 || iop->cmnd[1] == 0x06);
  }
  if (iop->cmnd[0] == 0xe4) { // Realtek
    return iop->cmnd_len >= 16 && iop->dxfer_dir == DXFER_FROM_DEVICE
      && (iop->cmnd[3] == 0x02 || iop->cmnd[3] == 0x06);
  }
  return false;
}

static bool scsi_command_is_allowed(const scsi_cmnd_io * iop)
{
  if (!iop || !iop->cmnd || !iop->cmnd_len)
    return false;

  switch (iop->cmnd[0]) {
    case 0x00: // TEST UNIT READY
      return iop->dxfer_dir == DXFER_NONE;
    case 0x1b: { // START STOP UNIT: only synchronous START, no eject or stop.
      static const uint8_t start[6] = { 0x1b, 0, 0, 0, 1, 0 };
      return iop->cmnd_len == sizeof(start) && iop->dxfer_len == 0
        && iop->dxfer_dir == DXFER_NONE
        && !memcmp(iop->cmnd, start, sizeof(start));
    }
    case 0x03: // REQUEST SENSE
    case 0x12: // INQUIRY
    case 0x1a: // MODE SENSE(6)
    case 0x25: // READ CAPACITY(10)
    case 0x5a: // MODE SENSE(10)
    case 0x9e: // SERVICE ACTION IN(16), including READ CAPACITY(16)
    case 0xa0: // REPORT LUNS
    case 0xa3: // MAINTENANCE IN, including REPORT SUPPORTED OPERATION CODES
      return iop->dxfer_dir == DXFER_FROM_DEVICE;
    case 0x4d: // LOG SENSE(10)
      // SP may save log parameters.  The current callers use neither SP nor
      // PPC, so only their standard read form needs to cross this seam.
      return iop->cmnd_len == 10 && iop->cmnd[1] == 0
        && iop->dxfer_dir == DXFER_FROM_DEVICE;
    case SAT_ATA_PASSTHROUGH_12:
      // The high bit selects the JMicron admin NVMe envelope; otherwise this
      // is a standard SAT ATA pass-through to a SATA device.
      if (iop->cmnd_len >= 2 && (iop->cmnd[1] & 0x80))
        return jmicron_nvme_command_is_allowed(iop);
      return ata_read_command_is_allowed(iop);
    case SAT_ATA_PASSTHROUGH_16:
      return ata_read_command_is_allowed(iop);
    case 0xe4:
    case 0xe6:
      return vendor_nvme_read_command_is_allowed(iop);
    default:
      return false;
  }
}

static const IOUSBInterfaceDescriptor * protocol_descriptor(
  IOUSBHostInterface * interface, uint8_t number, darwin_usb_protocol protocol,
  unsigned & alternate_count)
{
  alternate_count = 0;
  const IOUSBInterfaceDescriptor * selected = nullptr;
  const auto * configuration = [interface configurationDescriptor];
  const IOUSBDescriptorHeader * descriptor = nullptr;
  if (!configuration)
    return nullptr;
  while ((descriptor = IOUSBGetNextDescriptor(configuration, descriptor))) {
    if (descriptor->bDescriptorType != kUSBInterfaceDesc
        || descriptor->bLength < sizeof(IOUSBInterfaceDescriptor))
      continue;
    const auto * alt = (const IOUSBInterfaceDescriptor *)descriptor;
    if (alt->bInterfaceNumber != number)
      continue;
    ++alternate_count;
    if (!selected && alt->bInterfaceClass == kUSBMassStorageInterfaceClass
        && alt->bInterfaceSubClass == kUSBMassStorageSCSISubClass
        && alt->bInterfaceProtocol == (protocol == darwin_usb_protocol::uasp ? 0x62 : 0x50))
      selected = alt;
  }
  return selected;
}

static bool select_protocol(IOUSBHostInterface * interface, uint8_t number,
  darwin_usb_protocol protocol, std::string & error_message)
{
  unsigned alternate_count = 0;
  const auto * descriptor = protocol_descriptor(interface, number, protocol,
    alternate_count);
  if (!descriptor) {
    error_message = "requested USB protocol is not advertised by this interface";
    return false;
  }
  const uint8_t target_alternate = descriptor->bAlternateSetting;
  const auto * active = [interface interfaceDescriptor];
  if (protocol == darwin_usb_protocol::bot && alternate_count == 1
      && descriptor->bAlternateSetting == 0 && active
      && active->bLength >= sizeof(*active)
      && !memcmp(active, descriptor, sizeof(*active))) {
    // USB 2.0 9.4.10 permits a STALL for an interface with only its default
    // setting (e.g. BOT-only ASM1153E firmware). It is already selected;
    // BOT Reset Recovery below clears endpoint halts and command state.
    if (scsi_debugmode)
      lib_printf("USB interface: single default BOT setting; SET_INTERFACE not needed\n");
    return true;
  }
  NSError * error = nil;
  if (scsi_debugmode)
    lib_printf("USB interface: current=%u, requested=%u\n",
      active ? active->bAlternateSetting : 0xff, target_alternate);
  // Capture terminates the kernel transport but may preserve its alternate
  // setting. Select explicitly even when the descriptor already reports the
  // desired value: ASM2362 otherwise accepts command transfers without
  // completing status or data. Establish a fresh endpoint state before
  // creating pipes and streams, without changing the selected wire protocol.
  if (![interface selectAlternateSetting:target_alternate error:&error]) {
    error_message = std::string("unable to select USB protocol: ") + ns_error_string(error);
    return false;
  }
  return true;
}


bool darwin_usb_get_device_info(const char * selector,
  darwin_usb_device_info & info, int & error_number,
  std::string & error_message)
{
  error_number = 0;
  error_message.clear();
  if (!raw_usb_is_available()) {
    error_number = ENOSYS;
    error_message = "raw USB access requires macOS 10.15 or later with IOUSBHost";
    return false;
  }
  if (!parse_selector(selector, error_message)) {
    error_number = EINVAL;
    return false;
  }
  io_service_t service = resolve_selector(selector, error_message);
  if (!service) {
    error_number = ENODEV;
    return false;
  }
  const bool ok = get_device_info(service, info);
  IOObjectRelease(service);
  if (!ok) {
    error_number = ENODEV;
    error_message = "raw USB requires a single storage interface and a single "
      "whole disk with a verified LUN 0";
  }
  return ok;
}

bool darwin_usb_scan_devices(std::vector<darwin_usb_device_info> & devices,
  int & error_number, std::string & error_message)
{
  devices.clear();
  error_number = 0;
  error_message.clear();
  if (!raw_usb_is_available())
    return true;

  io_iterator_t iterator = MACH_PORT_NULL;
  kern_return_t kr = IOServiceGetMatchingServices(MACH_PORT_NULL,
    IOServiceMatching("IOUSBHostDevice"), &iterator);
  if (kr != KERN_SUCCESS) {
    error_number = EIO;
    error_message = "unable to enumerate IOUSBHostDevice services";
    return false;
  }

  io_service_t service = MACH_PORT_NULL;
  while ((service = IOIteratorNext(iterator))) {
    darwin_usb_device_info base_info;
    if (get_device_info(service, base_info))
      devices.push_back(base_info);
    IOObjectRelease(service);
  }
  IOObjectRelease(iterator);

  std::sort(devices.begin(), devices.end(),
    [](const darwin_usb_device_info & lhs,
       const darwin_usb_device_info & rhs) {
      return lhs.device_name < rhs.device_name;
    });
  return true;
}

darwin_usb_handle * darwin_usb_open(const char * selector, int & error_number,
  std::string & error_message)
{
  error_number = 0;
  error_message.clear();
  if (!raw_usb_is_available()) {
    error_number = ENOSYS;
    error_message = "raw USB access requires macOS 10.15 or later with IOUSBHost";
    return 0;
  }

  if (!parse_selector(selector, error_message)) {
    error_number = EINVAL;
    return 0;
  }

  @autoreleasepool {
    io_service_t service = resolve_selector(selector, error_message);
    if (!service) {
      error_number = ENODEV;
      return 0;
    }
    darwin_usb_device_info info;
    if (!get_device_info(service, info)) {
      IOObjectRelease(service);
      error_number = ENOTSUP;
      error_message = "raw USB requires a single storage interface and a single whole disk with a verified LUN 0";
      return 0;
    }

    std::string mounted;
    if (!check_mounted_volume(service, mounted, error_message)) {
      IOObjectRelease(service);
      error_number = EIO;
      return 0;
    }
    if (!mounted.empty()) {
      IOObjectRelease(service);
      error_number = EBUSY;
      error_message = strprintf(
        "%s is mounted (%s); unmount all volumes first, e.g. "
        "'diskutil unmountDisk %s'", info.device_name.c_str(),
        mounted.c_str(), info.device_name.c_str());
      return 0;
    }

    if (geteuid() != 0) {
      IOObjectRelease(service);
      error_number = EPERM;
      error_message = "IOUSBHost DeviceCapture requires root privileges";
      return 0;
    }

    NSError * ns_error = nil;
    IOUSBHostDevice * device = [[IOUSBHostDevice alloc]
      initWithIOService:service
      options:IOUSBHostObjectInitOptionsDeviceCapture
      queue:nil
      error:&ns_error
      interestHandler:nil];
    IOObjectRelease(service);
    if (!device) {
      error_number = EBUSY;
      error_message = std::string("unable to capture USB device: ")
        + ns_error_string(ns_error);
      return 0;
    }

    // Capture terminates the storage clients, but re-check once more in case
    // a volume mounted in the small window before capture.  Inspection can
    // fail while the media is tearing down; only refuse an observed mount.
    std::string late_mount;
    std::string late_mount_error;
    if (check_mounted_volume([device ioService], late_mount, late_mount_error)
        && !late_mount.empty()) {
      error_number = EBUSY;
      error_message = strprintf(
        "%s became mounted during capture (%s); unmount all volumes first",
        info.device_name.c_str(), late_mount.c_str());
      [device destroy];
      [device release];
      return 0;
    }

    const uint8_t interface_number = info.interface_number;
    const bool jms583 = info.vendor_id == 0x152d
      && info.product_id == 0x0583;
    // RTL9210 retains its old UAS session across capture. Recreate the
    // interfaces without kernel driver matching before opening new pipes.
    const bool rtl9210 = info.vendor_id == 0x0bda && info.product_id == 0x9210;
    IOUSBHostInterface * interface = nullptr;
    if (!rtl9210 || reset_usb_configuration(device, error_message))
      interface = find_mass_storage_interface(device,
        interface_number, error_message);
    if (interface && !select_protocol(interface, interface_number,
        info.protocol, error_message)) {
      [interface destroy];
      [interface release];
      interface = nil;
    }
    if (!interface) {
      [device destroy];
      [device release];
      error_number = ENODEV;
      return 0;
    }

    darwin_usb_handle * handle = new darwin_usb_handle;
    handle->uasp_requires_streams = info.vendor_id == 0x152d
      && info.product_id == 0x0562;
    handle->device = device;
    handle->interface = interface;
    handle->transport = info.protocol;
    handle->interface_number = interface_number;

    // Release everything acquired so far and report the failure.
    auto fail = [&](int err) -> darwin_usb_handle * {
      error_number = err;
      darwin_usb_close(handle);
      return nullptr;
    };

    if (handle->transport == darwin_usb_protocol::bot
        && (!copy_bot_pipes(interface, handle->bulk_in, handle->bulk_out,
          error_message)
          || !bot_reset_recovery(handle, &error_message)))
      return fail(ENODEV);
    if (handle->transport == darwin_usb_protocol::uasp) {
      if (!copy_uas_pipes(interface, handle->uas_command, handle->uas_status,
          handle->uas_data_in, handle->uas_data_out, error_message)
          || !try_enable_uas_streams(handle, error_message))
        return fail(ENODEV);
      if (scsi_debugmode)
        lib_printf("USB UASP streams: %s\n", handle->uas_streams_enabled
          ? "enabled" : "disabled");
    }
    if (scsi_debugmode)
      lib_printf("USB transport: system=%s, selected=%s\n",
        info.protocol == darwin_usb_protocol::uasp ? "UASP" : "BOT",
        darwin_usb_transport_name(handle));
    if (jms583) {
      // This bridge reports GOOD for TEST UNIT READY while the NVMe admin
      // path is asleep. Synchronous START UNIT wakes it without a delay.
      uint8_t start[6] = { 0x1b, 0, 0, 0, 1, 0 };
      uint8_t sense[32] = {};
      scsi_cmnd_io io = {};
      io.cmnd = start;
      io.cmnd_len = sizeof(start);
      io.dxfer_dir = DXFER_NONE;
      io.sensep = sense;
      io.max_sense_len = sizeof(sense);
      io.timeout = 5;
      if (!darwin_usb_scsi_pass_through(handle, &io, error_number,
          error_message) || io.scsi_status) {
        if (error_message.empty())
          error_message = "USB bridge failed to start the NVMe device";
        return fail(EIO);
      }
    }
    return handle;
  }
}

void darwin_usb_close(darwin_usb_handle * handle)
{
  if (!handle)
    return;
  @autoreleasepool {
    disable_uas_streams(handle);
    release_uas_pipes(handle->uas_command, handle->uas_status,
      handle->uas_data_in, handle->uas_data_out);
    if (handle->bulk_in)
      [handle->bulk_in release];
    if (handle->bulk_out)
      [handle->bulk_out release];
    if (handle->interface) {
      [handle->interface destroy];
      [handle->interface release];
    }
    if (handle->device) {
      [handle->device destroy];
      [handle->device release];
    }
  }
  delete handle;
}

const char * darwin_usb_transport_name(const darwin_usb_handle * handle)
{
  if (!handle)
    return "unknown";
  return (handle->transport == darwin_usb_protocol::uasp ? "UASP" : "BOT");
}

static bool short_transfer_allowed(const scsi_cmnd_io * iop)
{
  if (!iop || !iop->cmnd || !iop->cmnd_len)
    return false;
  switch (iop->cmnd[0]) {
    case 0x00: // TEST UNIT READY
    case 0x03: // REQUEST SENSE
    case 0x12: // INQUIRY
    case 0x1a: // MODE SENSE(6)
    case 0x4d: // LOG SENSE(10)
    case 0x5a: // MODE SENSE(10)
    case 0x9e: // SERVICE ACTION IN(16)
    case 0xa0: // REPORT LUNS
    case 0xa3: // MAINTENANCE IN
      return true;
    default:
      return false;
  }
}

static bool check_short_transfer(const scsi_cmnd_io * iop,
  int & error_number, std::string & error_message)
{
  if (iop->scsi_status != 0 || iop->resid <= 0
      || short_transfer_allowed(iop))
    return true;
  error_number = EIO;
  error_message = strprintf("Short raw USB transfer (%d bytes missing)",
    iop->resid);
  return false;
}

bool darwin_usb_scsi_pass_through(darwin_usb_handle * handle,
  scsi_cmnd_io * iop, int & error_number, std::string & error_message)
{
  if (!handle || !iop) {
    error_number = EINVAL;
    error_message = "invalid raw USB SCSI request";
    return false;
  }

  iop->resp_sense_len = 0;
  iop->scsi_status = 0;
  iop->resid = 0;

  if (handle->transport_failed) {
    error_number = EIO;
    error_message = "raw USB transport is failed; close it to reset the device";
    return false;
  }

  if (!scsi_command_is_allowed(iop)) {
    error_number = EPERM;
    error_message = "raw USB rejected a command outside its allowlist";
    return false;
  }

  if (iop->dxfer_len > INT_MAX) {
    error_number = EINVAL;
    error_message = "raw USB transfer is too large";
    return false;
  }
  if (iop->dxfer_len && !iop->dxferp) {
    error_number = EINVAL;
    error_message = "raw USB transfer has a null data buffer";
    return false;
  }

  if (handle->transport == darwin_usb_protocol::bot) {
    bot_result result = {};
    if (!bot_execute(handle, iop->cmnd, iop->cmnd_len, iop->dxfer_dir,
        iop->dxferp, iop->dxfer_len, iop->timeout, result, error_number,
        error_message))
      return false;

    iop->resid = (int)result.residue;
    if (result.status == 0)
      return check_short_transfer(iop, error_number, error_message);

    iop->scsi_status = SCSI_STATUS_CHECK_CONDITION;
    if (!iop->sensep || !iop->max_sense_len)
      return true;

    const size_t sense_length = std::min(iop->max_sense_len, (size_t)0xff);
    uint8_t request_sense[6] = { REQUEST_SENSE, 0, 0, 0,
      (uint8_t)sense_length, 0 };
    bot_result sense_result = {};
    if (!bot_execute(handle, request_sense, sizeof(request_sense),
        DXFER_FROM_DEVICE, iop->sensep, sense_length, iop->timeout,
        sense_result, error_number, error_message))
      return false;
    if (sense_result.status != 0 || sense_result.residue >= sense_length) {
      error_number = EIO;
      error_message = "BOT REQUEST SENSE failed";
      return false;
    }
    iop->resp_sense_len = sense_length - sense_result.residue;
    return true;
  }
  if (!uas_execute(handle, iop, error_number, error_message))
    return false;
  return check_short_transfer(iop, error_number, error_message);
}

} // namespace os_darwin
} // namespace smartmon
