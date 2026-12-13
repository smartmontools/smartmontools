/*
 * append_sprintf.cpp - 'append_[v]sprintf()' functions
 *
 * Home page of code is: https://www.smartmontools.org
 *
 * Copyright (C) 2026 Christian Franke
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <smartmon/utility.h>

namespace smartmon {
SMARTMON_BEGIN_VERSION_NAMESPACE

SMARTMON_DIAGNOSTIC_FORMAT_NONLITERAL_IGNORE

size_t append_vsprintf(char * str, size_t size, size_t index, const char * fmt, va_list ap)
{
  if (size == 0)
    return 0;
  if (index >= size) {
    str[size - 1] = '\0';
    return size;
  }

  int len = vsnprintf(str + index, size - index, fmt, ap);

  if (len < 0)
    str[index] = '\0';
  else if ((index += (size_t)len) > size)
    index = size;
  return index;
}

SMARTMON_DIAGNOSTIC_FORMAT_NONLITERAL_RESTORE

size_t append_sprintf(char * str, size_t size, size_t index, const char * fmt, ...)
{
  va_list ap; va_start(ap, fmt);
  size_t new_index = append_vsprintf(str, size, index, fmt, ap);
  va_end(ap);
  return new_index;
}

SMARTMON_END_VERSION_NAMESPACE
} // namespace smartmon
