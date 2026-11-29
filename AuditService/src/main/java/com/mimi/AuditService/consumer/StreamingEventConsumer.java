package com.mimi.AuditService.consumer;

import com.mimi.AuditService.dto.EventoRecienteDTO;
import com.mimi.AuditService.dto.MetricasStreamingDTO;
import com.mimi.AuditService.dto.StreamEventDTO;
import com.mimi.AuditService.service.AuditService;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.kafka.annotation.KafkaListener;
import org.springframework.kafka.support.KafkaHeaders;
import org.springframework.messaging.handler.annotation.Header;
import org.springframework.messaging.handler.annotation.Payload;
import org.springframework.stereotype.Component;

import java.time.Instant;
import java.util.Deque;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ConcurrentLinkedDeque;
import java.util.concurrent.atomic.AtomicLong;

@Slf4j
@Component
@RequiredArgsConstructor
public class StreamingEventConsumer {

    private static final int MAX_EVENTOS_RECIENTES = 20;

    private final AuditService auditService;

    // Métricas en memoria del grupo analytics-metrics-group (se reinician al reiniciar el servicio)
    private final Instant iniciadoEn = Instant.now();
    private final AtomicLong totalEventos = new AtomicLong();
    private final Map<String, AtomicLong> porServicio = new ConcurrentHashMap<>();
    private final Map<String, AtomicLong> porTipoEvento = new ConcurrentHashMap<>();
    private final Map<String, AtomicLong> porTopico = new ConcurrentHashMap<>();
    private final Deque<EventoRecienteDTO> ultimosEventos = new ConcurrentLinkedDeque<>();
    private volatile Instant ultimoEventoEn;

    @KafkaListener(
            topics = {"mimii.auth.eventos", "mimii.reservas.eventos"},
            groupId = "audit-service-group"
    )
    public void consumirEventoAuditoria(
            @Payload StreamEventDTO evento,
            @Header(KafkaHeaders.RECEIVED_TOPIC) String topic,
            @Header(KafkaHeaders.OFFSET) long offset) {

        if (evento == null || evento.getEventType() == null || evento.getSourceService() == null) {
            throw new IllegalArgumentException("Payload inválido o incompleto recibido en topic: " + topic);
        }

        log.info("[audit-service-group] Stream recibido [topic={}, offset={}]: {}", topic, offset, evento);
        auditService.registrarEvento(topic, offset, evento);
    }

    @KafkaListener(
            topics = {"mimii.auth.eventos", "mimii.reservas.eventos"},
            groupId = "analytics-metrics-group"
    )
    public void consumirEventoMetricas(
            @Payload StreamEventDTO evento,
            @Header(KafkaHeaders.RECEIVED_TOPIC) String topic) {

        if (evento == null || evento.getSourceService() == null) {
            return;
        }

        String servicio = evento.getSourceService();
        String tipo = evento.getEventType() != null ? evento.getEventType().toString() : "DESCONOCIDO";
        Instant ahora = Instant.now();

        long total = totalEventos.incrementAndGet();
        incrementar(porServicio, servicio);
        incrementar(porTipoEvento, tipo);
        incrementar(porTopico, topic);
        ultimoEventoEn = ahora;

        ultimosEventos.addFirst(new EventoRecienteDTO(servicio, tipo, topic, ahora));
        while (ultimosEventos.size() > MAX_EVENTOS_RECIENTES) {
            ultimosEventos.pollLast();
        }

        log.info("[analytics-metrics-group] Métrica en tiempo real -> total={} | {} tipo={} (topic={})",
                total, servicio, tipo, topic);
    }

    public MetricasStreamingDTO obtenerMetricasEnVivo() {
        return new MetricasStreamingDTO(
                iniciadoEn,
                totalEventos.get(),
                copiar(porServicio),
                copiar(porTipoEvento),
                copiar(porTopico),
                ultimoEventoEn,
                List.copyOf(ultimosEventos)
        );
    }

    private static void incrementar(Map<String, AtomicLong> contadores, String clave) {
        contadores.computeIfAbsent(clave, k -> new AtomicLong()).incrementAndGet();
    }

    private static Map<String, Long> copiar(Map<String, AtomicLong> origen) {
        Map<String, Long> resultado = new TreeMap<>();
        origen.forEach((clave, valor) -> resultado.put(clave, valor.get()));
        return resultado;
    }
}