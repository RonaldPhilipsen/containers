package main

import (
	"context"
	"errors"
	"log"
	"os"
	"strings"
	"sync"
	"syscall"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetrichttp"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/metric"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	semconv "go.opentelemetry.io/otel/semconv/v1.45.0"
	"go.opentelemetry.io/otel/trace"
	"golang.org/x/sys/unix"
)

// version is the image version, set at build time.
var version = "devel"

// The launcher uses the global OpenTelemetry API. Until setupTelemetry
// installs providers, every call is a no-op.
var (
	tracer = otel.Tracer("launcher")
	meter  = otel.Meter("launcher")

	clientStarts = must(meter.Int64Counter("jellyfin_desktop.client.starts",
		metric.WithUnit("{start}"),
		metric.WithDescription("Starts of the Jellyfin Desktop client")))
	clientExits = must(meter.Int64Counter("jellyfin_desktop.client.exits",
		metric.WithUnit("{exit}"),
		metric.WithDescription("Exits of the Jellyfin Desktop client, by exit code or signal")))
)

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

// state is what the observable gauges report.
var state struct {
	sync.Mutex
	clientStart time.Time    // zero when the client is not running
	sink        *audioChoice // the last sink detected, nil for none
}

func init() {
	must(meter.Int64ObservableGauge("jellyfin_desktop.client.up",
		metric.WithUnit("1"),
		metric.WithDescription("1 while the Jellyfin Desktop client runs"),
		metric.WithInt64Callback(func(_ context.Context, o metric.Int64Observer) error {
			state.Lock()
			defer state.Unlock()
			o.Observe(boolInt(!state.clientStart.IsZero()))
			return nil
		})))
	must(meter.Float64ObservableGauge("jellyfin_desktop.client.uptime",
		metric.WithUnit("s"),
		metric.WithDescription("Time since the running client started"),
		metric.WithFloat64Callback(func(_ context.Context, o metric.Float64Observer) error {
			state.Lock()
			defer state.Unlock()
			if !state.clientStart.IsZero() {
				o.Observe(time.Since(state.clientStart).Seconds())
			}
			return nil
		})))
	must(meter.Int64ObservableGauge("jellyfin_desktop.audio.sink",
		metric.WithUnit("1"),
		metric.WithDescription("The HDMI audio sink in use, as attributes (value 1)"),
		metric.WithInt64Callback(func(_ context.Context, o metric.Int64Observer) error {
			state.Lock()
			defer state.Unlock()
			if state.sink != nil {
				o.Observe(1, metric.WithAttributes(sinkAttributes(state.sink)...))
			}
			return nil
		})))
}

func boolInt(b bool) int64 {
	if b {
		return 1
	}
	return 0
}

// sinkAttributes describe the chosen sink, for the gauge and the spans.
func sinkAttributes(c *audioChoice) []attribute.KeyValue {
	caps := c.caps
	if caps == nil {
		caps = &sinkCaps{}
	}
	return []attribute.KeyValue{
		attribute.String("audio.sink.name", c.name()),
		attribute.String("audio.alsa.pcm", c.jack.pcmName()),
		attribute.Bool("audio.sink.eld", c.caps != nil),
		attribute.Int("audio.channels", max(caps.channels, 2)),
		attribute.String("audio.passthrough", strings.Join(caps.codecs, ",")),
		attribute.Bool("audio.sink.preferred", c.preferred),
	}
}

// recordSink stores the sink for the gauge.
func recordSink(c *audioChoice) {
	state.Lock()
	defer state.Unlock()
	state.sink = c
}

// recordStart counts a client start.
func recordStart(ctx context.Context) {
	clientStarts.Add(ctx, 1)
	state.Lock()
	defer state.Unlock()
	state.clientStart = time.Now()
}

// recordExit counts a client exit by exit code or signal.
func recordExit(ctx context.Context, ws syscall.WaitStatus) {
	clientExits.Add(ctx, 1, metric.WithAttributes(exitAttributes(ws)...))
	state.Lock()
	defer state.Unlock()
	state.clientStart = time.Time{}
}

func exitAttributes(ws syscall.WaitStatus) []attribute.KeyValue {
	if ws.Signaled() {
		return []attribute.KeyValue{attribute.String("process.exit.signal", unix.SignalName(ws.Signal()))}
	}
	return []attribute.KeyValue{semconv.ProcessExitCode(ws.ExitStatus())}
}

// spanError marks a span as failed.
func spanError(span trace.Span, err error) {
	span.RecordError(err)
	span.SetStatus(codes.Error, err.Error())
}

// telemetryEnabled reports whether an OTLP endpoint is configured.
func telemetryEnabled() bool {
	if strings.EqualFold(os.Getenv("OTEL_SDK_DISABLED"), "true") {
		return false
	}
	for _, v := range []string{"OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"} {
		if os.Getenv(v) != "" {
			return true
		}
	}
	return false
}

// shutdownTelemetry flushes and stops the providers. It is a no-op until
// setupTelemetry has run.
var shutdownTelemetry = func(context.Context) error { return nil }

// setupTelemetry installs OTLP/HTTP exporters for metrics and traces if an
// endpoint is configured. The exporters read the standard OTEL_* variables
// (endpoint, headers, certificate, OTEL_METRIC_EXPORT_INTERVAL), and the
// resource reads OTEL_SERVICE_NAME and OTEL_RESOURCE_ATTRIBUTES.
func setupTelemetry(ctx context.Context) error {
	if !telemetryEnabled() {
		return nil
	}
	res, err := resource.New(ctx,
		resource.WithTelemetrySDK(),
		resource.WithAttributes(semconv.ServiceName("jellyfin-desktop"), semconv.ServiceVersion(version)),
		resource.WithFromEnv(),
	)
	if err != nil {
		return err
	}
	metricExporter, err := otlpmetrichttp.New(ctx)
	if err != nil {
		return err
	}
	traceExporter, err := otlptracehttp.New(ctx)
	if err != nil {
		return err
	}
	mp := sdkmetric.NewMeterProvider(sdkmetric.WithResource(res),
		sdkmetric.WithReader(sdkmetric.NewPeriodicReader(metricExporter)))
	tp := sdktrace.NewTracerProvider(sdktrace.WithResource(res), sdktrace.WithBatcher(traceExporter))
	otel.SetMeterProvider(mp)
	otel.SetTracerProvider(tp)
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) { log.Printf("telemetry: %v", err) }))
	shutdownTelemetry = func(ctx context.Context) error {
		return errors.Join(tp.Shutdown(ctx), mp.Shutdown(ctx))
	}
	return nil
}

// exit flushes the telemetry for at most 3 seconds and exits.
func exit(code int) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := shutdownTelemetry(ctx); err != nil {
		log.Printf("telemetry: %v", err)
	}
	os.Exit(code)
}
