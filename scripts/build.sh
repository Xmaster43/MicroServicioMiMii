#!/bin/bash

# Reemplaza estos nombres con los nombres exactos de tus carpetas
SERVICES=(
  "AuthService"
  "ProductService"
  "ReservaService"
  "ServicioService"
  "UserService"
)

cd ..

for dir in "${SERVICES[@]}"; do
  if [ ! -d "$dir" ]; then
    echo "❌ Error: No se encontró la carpeta '$dir'"
    continue
  fi

  # Ejecuta en un subshell (para volver siempre a la carpeta raíz) y guarda la salida
  output=$(cd "$dir" && ./mvnw clean package -DskipTests 2>&1)
  
  if [ $? -ne 0 ]; then
    echo "❌ Error al compilar '$dir':"
    echo "$output"
    echo "-----------------------------------"
  fi

  echo "Compilado $dir"  

done

echo "Compilado correctamente los JARs"
