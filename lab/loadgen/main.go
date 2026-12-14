package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"math/rand"
	"net/http"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	baseURL := flag.String("url", "http://api.lab.test", "API base URL")
	apiVersion := flag.String("api", "v1", "API version: v1 or v2")
	rps := flag.Int("rps", 20, "target requests per second")
	duration := flag.Duration("duration", 5*time.Minute, "how long to run")
	workers := flag.Int("workers", 8, "concurrent workers")
	flag.Parse()

	if *apiVersion != "v1" && *apiVersion != "v2" {
		fmt.Fprintln(os.Stderr, "-api must be v1 or v2")
		os.Exit(2)
	}
	if *rps <= 0 || *workers <= 0 {
		fmt.Fprintln(os.Stderr, "-rps and -workers must be positive")
		os.Exit(2)
	}

	client := &http.Client{Timeout: 5 * time.Second}
	var ok, failed atomic.Int64
	deadline := time.Now().Add(*duration)
	interval := time.Duration(int64(time.Second) * int64(*workers) / int64(*rps))

	var wg sync.WaitGroup
	for i := 0; i < *workers; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for time.Now().Before(deadline) {
				start := time.Now()
				if err := createOrder(client, *baseURL, *apiVersion, id); err != nil {
					failed.Add(1)
				} else {
					ok.Add(1)
				}
				if sleep := interval - time.Since(start); sleep > 0 {
					time.Sleep(sleep)
				}
			}
		}(i)
	}
	wg.Wait()

	fmt.Printf("api=%s ok=%d failed=%d\n", *apiVersion, ok.Load(), failed.Load())
	if failed.Load() > 0 {
		os.Exit(1)
	}
}

func createOrder(client *http.Client, baseURL, apiVersion string, worker int) error {
	name := fmt.Sprintf("load-%d-%d", worker, rand.Intn(1_000_000))
	var body []byte
	var err error

	if apiVersion == "v2" {
		body, err = json.Marshal(map[string]any{
			"customer": map[string]string{"name": name},
			"amount":   map[string]any{"cents": 1999, "currency": "USD"},
		})
	} else {
		body, err = json.Marshal(map[string]any{
			"customer_name": name,
			"amount_cents":  1999,
			"currency":      "USD",
		})
	}
	if err != nil {
		return err
	}

	req, err := http.NewRequest(http.MethodPost, baseURL+"/api/"+apiVersion+"/orders", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("POST /api/%s/orders: %s", apiVersion, resp.Status)
	}
	return nil
}
