# Copyright 2020-2021, 2023, 2026 Google LLC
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

# Note: there can’t be any file starting with "bazel-" in the repository root
# due to https://github.com/bazelbuild/bazel/issues/10560.

load("@package_metadata//licenses/rules:license.bzl", "license")
load("@package_metadata//purl:purl.bzl", "purl")
load("@package_metadata//rules:package_metadata.bzl", "package_metadata")
load("@rules_elisp//elisp:elisp_library.bzl", "elisp_library")
load("@rules_elisp//elisp:elisp_manual.bzl", "elisp_manual")
load("@rules_elisp//elisp:elisp_test.bzl", "elisp_test")

package(
    default_package_metadata = [":package_metadata"],
    default_visibility = ["//visibility:private"],
)

licenses(["notice"])

package_metadata(
    name = "package_metadata",
    attributes = [":license"],
    purl = purl.builder().type("github").namespace("bazel-contrib").name("bazel.el").build(),
    visibility = ["//dev:__pkg__"],
)

license(
    name = "license",
    kind = "@package_metadata//licenses/spdx:Apache-2.0",
    text = "LICENSE",
)

exports_files(["LICENSE"])

elisp_library(
    name = "bazel",
    srcs = ["bazel.el"],
    visibility = ["//visibility:public"],
)

elisp_test(
    name = "bazel_test",
    srcs = [
        # We’d like to name this file “bazel-test.el”, but that’s impossible
        # due to https://github.com/bazelbuild/bazel/issues/10560.
        "test.el",
    ],
    args = [
        "$(rlocationpath //dev:log)",
        "$(rlocationpath @buildifier)",
    ],
    data = glob(["testdata/*"]) + [
        "test.erts",
        "//dev:log",
        "@buildifier",
    ],
    deps = [
        ":bazel",
        "@go-mode",
        "@refactor",
        "@rules_elisp//elisp/runfiles",
    ],
)

elisp_manual(
    name = "manual",
    src = "manual.org",
    out = "manual.texi",
)

# This rule assumes that Texinfo is installed locally.
genrule(
    name = "info",
    srcs = ["manual.texi"],
    outs = ["bazel.el.info"],
    cmd = "$${MAKEINFO:-makeinfo} --no-split --output=$@ -- $<",
    tags = ["manual"],
    visibility = ["//dev:__pkg__"],
)

exports_files(
    ["bazel.el"],
    visibility = ["//dev:__pkg__"],
)
