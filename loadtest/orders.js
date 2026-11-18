// Teste de carga do fast-platform (cria e le pedidos). Roda FORA do cluster: o k6 e o operador foram removidos dele.
//
//   kubectl --context admin@hellnet -n fast port-forward svc/fast-platform 18080:80 &
//   RATE=10 DURATION=1m k6 run ~/.talos/cluster/loadtest/orders.js
//
// ATENCAO: POST /orders grava no banco real do fast (append-only, sem DELETE) e publica no Kafka (Avro): as linhas criadas
// ficam registradas. Mantenha o volume baixo.
// Metricas no Prometheus (opcional): k6 run --out experimental-prometheus-rw --tag testid=orders ... com
// K6_PROMETHEUS_RW_SERVER_URL apontando para um port-forward do Prometheus (svc/prometheus, ns observability, :9090/api/v1/write).
import http from 'k6/http';
import { check } from 'k6';

const BASE = __ENV.BASE_URL || 'http://127.0.0.1:18080';
const RATE = Number(__ENV.RATE || 10);
const DURATION = __ENV.DURATION || '1m';

export const options = {
  scenarios: {
    orders: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: 20,
      maxVUs: 100,
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<500'],
    checks: ['rate>0.99'],
  },
};

function uuid() {
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
    const r = (Math.random() * 16) | 0;
    return (c === 'x' ? r : (r & 0x3) | 0x8).toString(16);
  });
}

export default function () {
  const riderId = uuid();
  const orderId = uuid();
  const headers = { 'Content-Type': 'application/json', rider_id: riderId };
  const body = JSON.stringify({
    id: orderId,
    rider_id: riderId,
    pickup_latitude: -23.55 + Math.random() * 0.05,
    pickup_longitude: -46.63 + Math.random() * 0.05,
    destination_latitude: -23.56 + Math.random() * 0.05,
    destination_longitude: -46.64 + Math.random() * 0.05,
  });

  const created = http.post(`${BASE}/orders`, body, { headers, tags: { op: 'create', name: 'POST /orders' } });
  check(created, { 'create 201': (r) => r.status === 201 });

  const got = http.get(`${BASE}/orders/${orderId}`, { headers, tags: { op: 'get', name: 'GET /orders/:id' } });
  check(got, { 'get 200': (r) => r.status === 200 });
}
