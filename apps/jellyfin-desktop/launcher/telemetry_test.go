package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/sdk/trace/tracetest"
)

// The tests share one set of in-memory providers, behind the global API
// that the launcher uses.
var (
	spans   = tracetest.NewSpanRecorder()
	metrics = sdkmetric.NewManualReader()
)

func TestMain(m *testing.M) {
	otel.SetTracerProvider(sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(spans)))
	otel.SetMeterProvider(sdkmetric.NewMeterProvider(sdkmetric.WithReader(metrics)))
	os.Exit(m.Run())
}

// collect returns the data points of a metric, keyed by their attributes.
func collect(t *testing.T, name string) map[attribute.Distinct]int64 {
	t.Helper()
	var rm metricdata.ResourceMetrics
	if err := metrics.Collect(context.Background(), &rm); err != nil {
		t.Fatal(err)
	}
	points := map[attribute.Distinct]int64{}
	for _, sm := range rm.ScopeMetrics {
		for _, m := range sm.Metrics {
			if m.Name != name {
				continue
			}
			switch d := m.Data.(type) {
			case metricdata.Sum[int64]:
				for _, p := range d.DataPoints {
					points[p.Attributes.Equivalent()] = p.Value
				}
			case metricdata.Gauge[int64]:
				for _, p := range d.DataPoints {
					points[p.Attributes.Equivalent()] = p.Value
				}
			}
		}
	}
	return points
}

func key(kv ...attribute.KeyValue) attribute.Distinct {
	set := attribute.NewSet(kv...)
	return set.Equivalent()
}

func TestSuperviseTelemetry(t *testing.T) {
	fastRestarts(t)
	none := key()
	exit1 := key(attribute.Int("process.exit.code", 1))
	exit0 := key(attribute.Int("process.exit.code", 0))
	starts, exits := collect(t, "jellyfin_desktop.client.starts")[none], collect(t, "jellyfin_desktop.client.exits")
	spansBefore := len(spans.Ended())

	count := filepath.Join(t.TempDir(), "count")
	script := `n=$(cat "$1" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$1"; [ $n -ge 2 ]`
	prepare := func(ctx context.Context) {
		_, span := tracer.Start(ctx, "prepare.test")
		span.End()
	}
	if code := supervise(testSupervisor(), []string{"/bin/sh", "-c", script, "sh", count}, prepare); code != 0 {
		t.Fatalf("supervise() = %d; want 0", code)
	}

	if got := collect(t, "jellyfin_desktop.client.starts")[none] - starts; got != 2 {
		t.Errorf("client.starts grew by %d; want 2", got)
	}
	after := collect(t, "jellyfin_desktop.client.exits")
	if got := after[exit1] - exits[exit1]; got != 1 {
		t.Errorf("client.exits{process.exit.code=1} grew by %d; want 1", got)
	}
	if got := after[exit0] - exits[exit0]; got != 1 {
		t.Errorf("client.exits{process.exit.code=0} grew by %d; want 1", got)
	}
	if up := collect(t, "jellyfin_desktop.client.up")[none]; up != 0 {
		t.Errorf("client.up = %d after the exit; want 0", up)
	}

	// Two traces: client.start with prepare, and the second one with the
	// restart delay before it.
	byName := map[string][]sdktrace.ReadOnlySpan{}
	for _, s := range spans.Ended()[spansBefore:] {
		byName[s.Name()] = append(byName[s.Name()], s)
	}
	roots := byName["client.start"]
	if len(roots) != 2 || len(byName["prepare.test"]) != 2 || len(byName["restart.delay"]) != 1 {
		t.Fatalf("spans = %v; want 2 client.start, 2 prepare.test, 1 restart.delay", byName)
	}
	for i, root := range roots {
		if got := root.Attributes(); len(got) != 1 || got[0] != attribute.Int("client.start.attempt", i+1) {
			t.Errorf("client.start %d attributes = %v", i, got)
		}
		if p := byName["prepare.test"][i]; p.Parent().SpanID() != root.SpanContext().SpanID() {
			t.Errorf("prepare.test %d is not a child of client.start", i)
		}
	}
	if d := byName["restart.delay"][0]; d.Parent().SpanID() != roots[1].SpanContext().SpanID() {
		t.Error("restart.delay is not a child of the second client.start")
	}
}

func TestAudioSinkGauge(t *testing.T) {
	t.Cleanup(func() { recordSink(nil) })
	recordSink(&audioChoice{jack: hdmiJack{"PCH", 0, 3, 0}, caps: parseELD(marantzELD), preferred: true})
	want := key(
		attribute.String("audio.sink.name", "marantz-AVR"),
		attribute.String("audio.alsa.pcm", "hdmi:CARD=PCH,DEV=0"),
		attribute.Bool("audio.sink.eld", true),
		attribute.Int("audio.channels", 2),
		attribute.String("audio.passthrough", "ac3,eac3,truehd"),
		attribute.Bool("audio.sink.preferred", true),
	)
	got := collect(t, "jellyfin_desktop.audio.sink")
	if len(got) != 1 || got[want] != 1 {
		t.Errorf("audio.sink = %v; want one point with the Marantz attributes", got)
	}

	recordSink(nil)
	if got := collect(t, "jellyfin_desktop.audio.sink"); len(got) != 0 {
		t.Errorf("audio.sink without a sink = %v; want no points", got)
	}
}

func TestTelemetryEnabled(t *testing.T) {
	for _, v := range []string{"OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "OTEL_SDK_DISABLED"} {
		t.Setenv(v, "")
	}
	if telemetryEnabled() {
		t.Error("enabled without an endpoint")
	}
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://collector:4318")
	if !telemetryEnabled() {
		t.Error("disabled with an endpoint")
	}
	t.Setenv("OTEL_SDK_DISABLED", "true")
	if telemetryEnabled() {
		t.Error("enabled with OTEL_SDK_DISABLED=true")
	}
}
