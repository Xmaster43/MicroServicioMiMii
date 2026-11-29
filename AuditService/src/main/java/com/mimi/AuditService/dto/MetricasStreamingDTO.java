package com.mimi.AuditService.dto;

import java.time.Instant;
import java.util.List;
import java.util.Map;

public record MetricasStreamingDTO(
        Instant desde,
        long totalEventos,
        Map<String, Long> porServicio,
        Map<String, Long> porTipoEvento,
        Map<String, Long> porTopico,
        Instant ultimoEventoEn,
        List<EventoRecienteDTO> ultimosEventos
) {}
