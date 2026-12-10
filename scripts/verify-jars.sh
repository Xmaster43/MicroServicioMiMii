#!/bin/bash

SERVICES=(
  "AuthService"
  "ProductService"
  "ReservaService"
  "ServicioService"
  "UserService"
)

cd ..

for service in "${SERVICES[@]}"; do
  jar_path="$service/target/${service}-0.0.1-SNAPSHOT.jar"

  if [ ! -f "$jar_path" ]; then
    echo "❌ [$service] No se encontró el JAR: $jar_path"
    continue
  fi

  tomcat_count=$(unzip -l "$jar_path" | grep -c tomcat-embed)
  boot_inf_count=$(unzip -l "$jar_path" | grep -c BOOT-INF)

  if [ "$tomcat_count" -ne 0 ]; then
    echo "❌ [$service] Se coló tomcat-embed ($tomcat_count coincidencias)"
  fi

  if [ "$boot_inf_count" -ne 0 ]; then
    echo "❌ [$service] Se coló BOOT-INF ($boot_inf_count coincidencias)"
  fi
done