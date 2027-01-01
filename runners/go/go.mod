module github.com/clogd/clogd-bench/runners/go

go 1.22

require github.com/clogd/clogd-go v0.0.0

// Build against the checkout in implementations/, not the published module: the benchmark measures
// the code, not a release. The version above is a placeholder that the replace makes irrelevant.
replace github.com/clogd/clogd-go => ../../implementations/clogd-go
