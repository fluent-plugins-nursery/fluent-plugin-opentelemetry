## [Unreleased]

## [0.6.1] - 2027-01-02

Improvements:

- gRPC support is no longer experimental (PR #71)
- out_opentelemetry: warn when unknown fields or enum names are ignored, because the receiver does not get them (PR #68)
- Recommend `grpc` 1.84.1 or later to avoid known vulnerabilities (PR #65)

Fixes:

- out_opentelemetry: ignore unknown fields in grpc as in http, instead of failing all records in the request (PR #67)
- in_opentelemetry: release the threads of gRPC clients that went down, in about 2 minutes (PR #66)
- out_opentelemetry: stop repeating the "Skipped invalid records" warning with `<match **>` (PR #69)

## [0.6.0] - 2027-01-01

Breaking Changes:

- out_opentelemetry: stop retrying gRPC errors that can never succeed, and add retryable_status_codes parameter in grpc (PR #60)
  - Fluentd moves the chunk to `<secondary>` or to the backup directory instead. If the receiver is in_opentelemetry of v0.5.4 or earlier, add `UNKNOWN` to `retryable_status_codes`.
- in_opentelemetry: use 100 threads instead of 30 in grpc, and add thread_pool_size parameter (PR #63)
  - If the number of threads or the memory is limited, set `thread_pool_size 30` to use the same number of threads as before.

Improvements:

- in_opentelemetry: accept gRPC messages up to 32MB instead of 4MB, and add message_size_limit parameter in grpc (PR #62)

Fixes:

- in_opentelemetry: return UNAVAILABLE to gRPC clients when the buffer is full, so that they can retry (PR #61)
- in_opentelemetry: write gRPC errors to the Fluentd log instead of stdout (PR #61)
- in_opentelemetry: stop emitting a `null` record when a gRPC message is rejected (PR #62)

## [0.5.4] - 2026-09-04

Fixes:

- Apply <transport tls> ca_path to HTTP connections (#55)
- Apply <transport tls> settings to gRPC connections (#54)
- out_opentelemetry: skip invalid records instead of failing the chunk (#53)

## [0.5.3] - 2026-06-25

Fixes:

- in_opentelemetry: enforce size limits on incoming payloads

## [0.5.2] - 2026-03-15

Improvements:

- out_opentelemetry: add BatchProcessor for bulk transfer (#33)

## [0.5.1] - 2026-02-09

Fixes:

- gem: add win32ole gem as dependency for Ruby 4.0 (#30)

## [0.5.0] - 2026-02-01

Improvements:

- out_opentelemetry: add gRPC keep alive settings (#29)
- in_opentelemetry_metrics: add Fluentd CPU and memory usage metrics (#21)
- out_opentelemetry: reuse the connection in grpc (#19)
- out_opentelemetry: add timeout parameter in grpc (#18)
- out_opentelemetry: add compress parameter in grpc (#17)
- ProtocolBuffer: update OTLP v1.9.0

Fixes:

- out_opentelemetry: fix memory leak by explicitly consuming response body (#27)
- out_opentelemetry: Fix buffer handling to support buffered flush modes (#26)
- in_opentelemetry_metrics: add process id in CPU and memory usage
- in_opentelemetry: Ensure request body is closed to prevent socket leaks (#25)
- in_opentelemetry: fix "Errno::EMFILE: Too many open files" error by reusing connection (#23)
- in_opentelemetry: stop the grpc server explicitly
- http_output_handler: Fix HTTP response handling to accept all 2xx success status codes (#13)

Breaking Changes:

- in_opentelemetry_metrics: rename attribute key name with dot separation
- in_opentelemetry_metrics: rename metrics to use dot notation instead of underscores (#28)

## [0.4.0] - 2025-10-10

- in_opentelemetry_metrics: Add plugin to support fluentd metrics export (#10)

## [0.3.0] - 2025-07-23

- in_opentelemetry: add ${type} placeholder support in tag parameter (#8)
- in_opentelemetry: use String for record keys (#6)

## [0.2.0] - 2025-06-26

- Make gRPC sending and receiving optional (#4)
  - To use gRPC sending and receiving, you need to install `grpc` gem manually.

## [0.1.0] - 2025-03-31

- Initial release
