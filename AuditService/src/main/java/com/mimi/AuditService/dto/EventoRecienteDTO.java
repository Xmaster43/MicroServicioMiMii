package com.mimi.AuditService.dto;

import java.time.Instant;

public record EventoRecienteDTO(
        String servicio,
        String tipoEvento,
        String topico,
        Instant recibidoEn
) {}
