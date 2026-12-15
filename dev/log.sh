#!/bin/sh

# Copyright 2026 Philipp Stephani
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Logging process wrapper.  Requires LOG_PROGRAM, LOG_ARGS_FILE, LOG_STATUS_FILE
# and LOG_STDERR_FILE to be set in the environment.

set -fu

printf '%s\n' "$@" > "${LOG_ARGS_FILE:?}"

{
    {
        # Note that Dash doesn’t support “1>&3-” here, even though it’s required
        # by POSIX.
        command -- "${LOG_PROGRAM:?}" "$@" 2>&1 1>&3
        printf %s "$?" > "${LOG_STATUS_FILE:?}"
    } | tee -- "${LOG_STDERR_FILE:?}" 1>&2
} 3>&1

exit "$(cat -- "${LOG_STATUS_FILE:?}")"
